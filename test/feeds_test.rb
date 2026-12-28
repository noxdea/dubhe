# frozen_string_literal: true

require_relative "test_helper"

class FeedsTest < Minitest::Test
  # Serves the pages of a site; anything else is a 404.
  class Site
    attr_reader :requests

    def initialize(pages)
      @pages = pages
      @requests = []
    end

    def get(url, headers: {})
      @requests << url
      return FakeFetcher::Response.new(status: 304, headers: {}, body: "", uri: url) if headers["If-None-Match"]

      body = @pages[url]
      FakeFetcher::Response.new(status: body ? 200 : 404, headers: {"etag" => "v1"}, body: body.to_s, uri: url)
    end
  end

  OLD = Time.utc(2026, 1, 1)
  NEW = Time.utc(2026, 9, 1)

  def setup
    @root = Dir.mktmpdir
    @store = Dubhe::Store.new(root: @root)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def feed(title, entries)
    items = entries.map do |name, date|
      "<item><guid>#{name}</guid><title>#{name}</title><pubDate>#{date.rfc2822}</pubDate>" \
        "<lastBuildDate>#{date.rfc2822}</lastBuildDate><description>body of #{name}</description></item>"
    end
    "<rss version=\"2.0\"><channel><title>#{title}</title><link>https://#{title.downcase}.test/</link>#{items.join}</channel></rss>"
  end

  def feeds(pages, now: NEW)
    Dubhe::Sources::Feeds.new(store: @store, fetcher: Site.new(pages), clock: -> { now })
  end

  def two_feeds
    source = feeds({"https://a.test/feed" => feed("A", "old" => OLD, "new" => NEW), "https://b.test/feed" => feed("B", "other" => NEW)})
    a = source.subscribe("https://a.test/feed")
    b = source.subscribe("https://b.test/feed")
    source.refresh
    [source, a, b]
  end

  # Answers a request only once another server is asked too, and notes parallel requests to one server.
  class Meeting < Site
    attr_reader :crowded

    def initialize(pages, servers)
      super(pages)
      @servers = servers
      @asked = Hash.new(0)
      @seen = {}
      @lock = Mutex.new
      @arrival = ConditionVariable.new
    end

    def get(url, headers: {})
      host = URI(url).host
      @lock.synchronize do
        @crowded = true if (@asked[host] += 1) > 1
        @seen[host] = true
        @arrival.broadcast
        @arrival.wait(@lock, 5) while @seen.length < @servers && @asked[host].positive? && !@late
        @late ||= @seen.length < @servers
      end
      raise IOError, "gone" if url.end_with?("gone")

      super
    ensure
      @lock.synchronize { @asked[host] -= 1 }
    end
  end

  def test_refresh_asks_several_servers_at_once_and_each_server_once_at_a_time
    urls = %w[https://a.test/1 https://b.test/gone https://a.test/2 https://c.test/1]
    pages = urls.to_h { |url| [url, feed(url[8..], "entry" => NEW)] }
    source = Dubhe::Sources::Feeds.new(store: @store, fetcher: Meeting.new(pages, 3), clock: -> { NEW }, concurrency: 3)
    urls.each { |url| source.add(url) }
    entries = source.refresh
    ids = source.subscriptions.map(&:id)
    assert_equal [ids[0], ids[2], ids[3]], entries.map { |entry| entry.id[/\A[^:]+/] }
    assert_equal({ids[1] => "gone"}, source.last_errors.transform_values(&:message))
    assert_equal ["a.test/1", "https://b.test/gone", "a.test/2", "c.test/1"], source.subscriptions.map(&:title)
    assert_equal [0, 1, 0, 0], source.subscriptions.map(&:failures)
    fetcher = source.instance_variable_get(:@fetcher)
    refute fetcher.crowded
    refute fetcher.instance_variable_get(:@late)
    assert_raises(ArgumentError) { Dubhe::Sources::Feeds.new(store: @store, concurrency: 0) }
  end

  def test_refresh_waits_as_long_as_an_overloaded_server_asks
    {["429", "7200"] => 7200, ["503", (NEW + 9000).httpdate] => 9000, ["503", "soon"] => 300, ["429", "5"] => 300,
      ["500", "7200"] => 300, ["429", "99999999"] => 604_800}.each do |(status, value), delay|
      fetcher = Object.new
      fetcher.define_singleton_method(:get) do |url, headers: {}|
        FakeFetcher::Response.new(status: status.to_i, headers: {"retry-after" => value}, body: "", uri: url)
      end
      source = Dubhe::Sources::Feeds.new(subscriptions: [{url: "https://a.test/feed"}], store: @store, fetcher: fetcher, clock: -> { NEW })
      assert_empty source.refresh
      assert_equal delay, source.subscriptions.first.next_refresh_at - NEW, value
      assert_match(/HTTP #{status}/, source.last_errors.values.first.message)
    end
  end

  def test_subscribe_finds_the_feed_of_a_web_page
    page = <<~HTML
      <link rel="alternate" type="application/json" href="/wp-json/wp/v2/pages/1">
      <link rel="alternate" type="application/rss+xml" href="/gone.xml">
      <link rel="alternate" type="application/rss+xml" href="/feed.xml">
    HTML
    source = feeds({"https://a.test" => page, "https://a.test/wp-json/wp/v2/pages/1" => "{\"id\":1}",
      "https://a.test/feed.xml" => feed("A", "one" => NEW)})
    subscription = source.subscribe(" a.test ", group: "News")

    assert_equal ["https://a.test/feed.xml", "A", "https://a.test/", "News"],
      [subscription.url, subscription.title, subscription.site_url, subscription.group]
    assert_equal ["one"], source.refresh.map(&:title)
    assert_equal subscription.id, source.subscribe("feed://a.test/feed.xml").id
    assert_equal 1, source.subscriptions.length
  end

  def test_subscribe_reports_an_address_without_a_feed
    source = feeds({"https://a.test" => "<p>Hello</p>"})

    assert_includes assert_raises(Dubhe::Error) { source.subscribe("a.test") }.message, "no feed found"
    assert_raises(Dubhe::Error) { source.subscribe("https://missing.test") }
    assert_empty source.subscriptions
  end

  def test_subscribe_tries_a_bounded_number_of_links
    links = (1..50).map { |number| "<link rel=alternate type=application/rss+xml href=/#{number}>" }.join
    source = feeds({"https://a.test" => links})

    assert_raises(Dubhe::Error) { source.subscribe("a.test") }
    assert_equal 6, source.instance_variable_get(:@fetcher).requests.length
  end

  def test_entries_and_unread_counts_of_one_subscription
    source, a, b = two_feeds
    @store.update_state(source.entries(subscription: a).first.id, state: :read)

    assert_equal %w[old new], source.entries(subscription: a).map(&:title)
    assert_equal %w[other], source.entries(subscription: b.id).map(&:title)
    assert_equal({a.id => 1, b.id => 1}, source.unread_counts)
  end

  def test_an_unchanged_feed_returns_only_its_own_entries
    source, = two_feeds

    assert_equal %w[new other], source.refresh(force: true).map(&:title).sort
  end

  def test_a_chosen_title_and_group_survive_a_refresh
    source, a, = two_feeds
    source.update(a.id, title: "Mine", group: "News")
    source.instance_variable_get(:@fetcher).then { |site| site.define_singleton_method(:get) { |url, **| super(url) } }
    source.refresh(force: true)

    assert_equal [["Mine", "News"], ["B", nil]], feeds({}).subscriptions.map { |value| [value.title, value.group] }
    source.update(a.id, title: nil)
    source.refresh(force: true)
    assert_equal "A", source.subscriptions.first.title
    assert_nil source.update("unknown", title: "x")
    assert_raises(ArgumentError) { source.update(a.id, url: "https://c.test/") }
  end

  def test_prune_deletes_old_read_entries_for_good
    source, a, = two_feeds
    old = source.entries(subscription: a).find { |entry| entry.title == "old" }
    assert_empty source.prune(before: NEW)

    @store.update_state(old.id, state: :read, starred: true)
    assert_empty source.prune(before: NEW)

    @store.update_state(old.id, starred: false)
    assert_equal ["old"], source.prune(before: NEW).map(&:title)
    assert_nil @store.body(old.id)
    source.instance_variable_get(:@fetcher).then { |site| site.define_singleton_method(:get) { |url, **| super(url) } }
    assert_equal %w[new other], source.refresh(force: true).map(&:title)
    @store.compact!
    assert_equal %w[new other], feeds({}).entries.map(&:title)
    assert @store.deleted?(old.id)
    assert_nil @store.entry(old.id)
  end

  def test_an_article_replaces_the_summary_until_further_notice
    link = "<link>https://a.test/one</link><enclosure url=\"https://a.test/a.mp3\" type=\"audio/mpeg\" length=\"3\"/></item>"
    page = "<body><nav>Menu</nav><article><p onclick='x()'>#{"The whole article. " * 9}<img src='https://a.test/i.png'></p></article></body>"
    source = feeds({"https://a.test/feed" => feed("A", "one" => NEW).sub("</item>", link), "https://a.test/one" => page, "https://a.test/empty" => "<p>Hi</p>"})
    source.subscribe("https://a.test/feed")
    entry = source.refresh.first
    assert_includes source.fetch_article(entry).content, "The whole article."
    source.instance_variable_get(:@fetcher).then { |site| site.define_singleton_method(:get) { |url, **| super(url) } }
    source.refresh(force: true)

    [source, feeds({})].each do |current|
      body = current.fetch_body(entry)
      assert_includes body.content, "The whole article."
      refute_match(/Menu|onclick| src=/, body.content)
      assert_equal ["https://a.test/one", {"blocked_count" => 1, "article" => true}, ["https://a.test/a.mp3"]], [body.base_url, body.headers, body.attachments.map(&:url)]
    end
    assert_raises(Dubhe::Error) { source.fetch_article(entry.with(url: "https://a.test/empty")) }
    assert_raises(Dubhe::Error) { source.fetch_article(entry.with(url: nil)) }
    assert_includes source.fetch_body(entry).content, "The whole article."
  end

  def test_relative_links_start_from_the_xml_base_of_the_entry
    atom = <<~XML
      <feed xmlns="http://www.w3.org/2005/Atom"><title>A</title><id>f</id><updated>2026-01-01T00:00:00Z</updated>
      <entry xml:base="https://files.test/2026/"><title>based</title><id>1</id><updated>2026-01-01T00:00:00Z</updated>
      <link href="https://a.test/posts/1"/><content type="html">&lt;a href="more"&gt;more&lt;/a&gt;</content></entry>
      <entry><title>plain</title><id>2</id><updated>2026-01-01T00:00:00Z</updated>
      <link href="https://a.test/posts/2"/><content type="html">&lt;a href="more"&gt;more&lt;/a&gt;</content></entry></feed>
    XML
    source = feeds({"https://a.test/feed" => atom})
    source.subscribe("https://a.test/feed")
    bodies = source.refresh.to_h { |entry| [entry.title, source.fetch_body(entry)] }
    assert_equal({"based" => "https://files.test/2026/", "plain" => "https://a.test/posts/2"}, bodies.transform_values(&:base_url))
    assert_includes bodies["based"].content, "https://files.test/2026/more"
  end

  def test_removing_a_feed_with_its_entries_lets_it_come_back
    source, a, = two_feeds
    source.remove(a.id, entries: true)
    assert_equal %w[other], source.entries.map(&:title)

    source.subscribe("https://a.test/feed")
    source.refresh
    assert_equal %w[new old other], source.entries.map(&:title).sort
  end

  # Answers every request with the same response.
  def answer(body = "", status: 200, headers: {}, uri: nil)
    fetcher = Object.new
    fetcher.define_singleton_method(:get) { |url, headers: nil| FakeFetcher::Response.new(status: status, headers: response_headers, body: body, uri: uri || url) }
    fetcher.define_singleton_method(:response_headers) { headers }
    fetcher
  end

  def source_of(fetcher, subscriptions = [{url: "https://a.test/feed"}], now: NEW, **options)
    Dubhe::Sources::Feeds.new(subscriptions: subscriptions, store: @store, fetcher: fetcher, clock: -> { now }, **options)
  end

  def test_two_servers_are_asked_at_once
    urls = %w[https://a.test/1 https://b.test/1]
    fetcher = Meeting.new(urls.to_h { |url| [url, feed("A", "entry" => NEW)] }, 2)
    source_of(fetcher, urls.map { |url| {url: url} }, concurrency: 2).refresh
    refute fetcher.instance_variable_get(:@late)
  end

  def test_subscriptions_keep_their_details
    details = {url: "https://a.test/feed", title: "A", site_url: "https://a.test/", group: "G", etag: "v1", last_modified: "today",
      interval: 60, next_refresh_at: NEW + 0.5, failures: 2}
    source = source_of(answer, [details, details.transform_keys(&:to_s), {url: "https://b.test/feed"}], interval: 90)
    assert_equal [details, details], source.subscriptions.first(2).map { |value| value.to_h.except(:id) }
    assert_equal [90, nil, 0], source.subscriptions.last.to_h.values_at(:interval, :next_refresh_at, :failures)
    assert_equal source.subscriptions, source_of(answer, source.subscriptions).subscriptions
  end

  def test_refresh_asks_only_feeds_that_are_due
    subscriptions = [{url: "https://a.test/feed", next_refresh_at: NEW}, {url: "https://b.test/feed", next_refresh_at: NEW + 1}]
    source = source_of(answer(feed("A", "one" => NEW)), subscriptions)
    assert_equal 1, source.refresh.length
    assert_equal [NEW + 3600, NEW + 1], source.subscriptions.map(&:next_refresh_at)
    assert_equal source.subscriptions.map(&:next_refresh_at), feeds({}).subscriptions.map(&:next_refresh_at)
  end

  def test_refresh_waits_longer_after_each_failure
    {0 => 300, 1 => 900, 2 => 2700, 9 => 21_600}.each do |failures, delay|
      source = source_of(answer(status: 500), [{url: "https://a.test/feed", failures: failures}])
      source.refresh
      assert_equal [NEW + delay, failures + 1], source.subscriptions.first.to_h.values_at(:next_refresh_at, :failures)
    end
    fetcher = answer(status: 500)
    source = source_of(fetcher)
    source.refresh
    fetcher.define_singleton_method(:get) { |url, **| FakeFetcher::Response.new(status: 304, headers: {}, body: "", uri: url) }
    source.refresh(force: true)
    assert_empty source.last_errors
    assert_equal [NEW + 3600, 0], source.subscriptions.first.to_h.values_at(:next_refresh_at, :failures)
  end

  def test_only_successful_answers_are_read
    {200 => 1, 299 => 1, 100 => 0, 300 => 0}.each do |status, count|
      assert_equal count, source_of(answer(feed("A", "one" => NEW), status: status)).refresh.length, status
    end
  end

  def test_changes_are_kept_and_reported
    source, a, b = two_feeds
    assert_equal "Mine", source.update(a.id, title: "Mine").title
    assert_equal %w[Mine B], feeds({}).subscriptions.map(&:title)
    assert_equal [true, false], [source.remove(b.id), source.remove(b.id)]
    assert_equal %w[Mine], feeds({}).subscriptions.map(&:title)
    assert_equal %w[new], source.entries(filter: ->(entry) { entry.title == "new" }).map(&:title)
    reader = Dubhe::Reader.new(sources: [source], store: @store)
    assert_equal "body of new", reader.open(source.entries.find { |entry| entry.title == "new" }).content
  end

  def test_prune_keeps_entries_that_are_new_or_undated
    published = "<rss><channel><title>A</title>#{{"old" => OLD, "border" => NEW}.map { |name, date| "<item><guid>#{name}</guid><title>#{name}</title><pubDate>#{date.rfc2822}</pubDate></item>" }.join}" \
      "<item><guid>undated</guid><title>undated</title></item></channel></rss>"
    source = source_of(answer(published))
    source.refresh
    assert_equal ["old"], source.prune(before: NEW, unread: true).map(&:title)
  end

  def test_addresses_start_from_where_a_redirect_led
    moved = {uri: "https://b.test/dir/page"}
    source = source_of(answer("<rss><channel><title>A</title><item><guid>1</guid><link>one</link></item></channel></rss>", **moved))
    assert_equal ["https://b.test/dir/one"], source.refresh.map(&:url)

    entry = source.entries.first
    article = "<article><p>#{"The whole article. " * 9}<a href='more'>more</a></p></article>"
    body = source_of(answer(article, **moved)).fetch_article(entry)
    assert_equal "https://b.test/dir/page", body.base_url
    assert_includes body.content, "https://b.test/dir/more"
    error = assert_raises(Dubhe::Error) { source_of(answer(article, headers: {"content-type" => "application/pdf"})).fetch_article(entry) }
    assert_includes error.message, "application/pdf"

    site = Site.new({"https://b.test/dir/feed" => feed("B", "one" => NEW)})
    site.define_singleton_method(:get) do |url, **options|
      url == "https://a.test" ? FakeFetcher::Response.new(status: 200, headers: {}, body: "<link rel=alternate type=application/rss+xml href=feed>", uri: "https://b.test/dir/page") : super(url, **options)
    end
    assert_equal "https://b.test/dir/feed", source_of(site, []).subscribe("a.test").url
  end

  def test_discovery_takes_only_alternate_links_to_feeds
    html = '<link rel="stylesheet" type="application/rss+xml" href="/style"><link rel="alternate" type="text/html" href="/fr">' \
      '<link rel="alternate" type="application/rss+xml"><link rel="alternate" type="application/rss+xml" href="">'
    assert_empty Dubhe::Sources::Feeds.discover(html, base_url: "https://a.test/")
  end
end
