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
    assert_equal [ids[1]], source.last_errors.keys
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
    source.fetch_article(entry)
    source.instance_variable_get(:@fetcher).then { |site| site.define_singleton_method(:get) { |url, **| super(url) } }
    source.refresh(force: true)

    [source, feeds({})].each do |current|
      body = current.fetch_body(entry)
      assert_includes body.content, "The whole article."
      refute_match(/Menu|onclick| src=/, body.content)
      assert_equal ["https://a.test/one", 1, ["https://a.test/a.mp3"]], [body.base_url, body.headers["blocked_count"], body.attachments.map(&:url)]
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
end
