# frozen_string_literal: true

require_relative "test_helper"
require "socket"

class ReadingTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir
    @store = Dubhe::Store.new(root: File.join(@root, "store"))
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def entry(id = "id", **values)
    Dubhe::Entry.new(**{id: id, source_id: "s", title: "T", author: nil, published_at: nil, updated_at: nil,
      url: nil, summary: nil, tags: ["ruby"], state: :unread, parent_id: nil}, **values)
  end

  def body(content, kind: :html, **values)
    Dubhe::Body.new(**{kind: kind, content: content, base_url: nil, attachments: [], headers: {}}, **values)
  end

  def rss(description, extra = "")
    "<rss version=\"2.0\"><channel><title>Ex</title><item><guid>1</guid><title>One</title><link>/one</link>" \
      "<description><![CDATA[#{description}]]></description>#{extra}</item></channel></rss>"
  end

  def feeds(content, **options)
    source = Dubhe::Sources::Feeds.new(store: @store, fetcher: FakeFetcher.new(content, **options))
    source.add("https://example.test/feed.xml")
    source
  end

  def docs(files, directory: "notes")
    root = File.join(@root, directory)
    files.each do |name, content|
      path = File.join(root, name)
      FileUtils.mkdir_p(File.dirname(path))
      File.binwrite(path, content)
    end
    Dubhe::Sources::Docs.new(root: root, store: @store)
  end

  def mail(content, name: "message.eml")
    path = File.join(@root, name)
    File.binwrite(path, content)
    Dubhe::Sources::Mail.new(path: path, store: @store)
  end

  def render(html, **options)
    Dubhe::Render.call(Jabbah.parse(html), **options)
  end

  # Serves one connection, then returns the address.
  def serve(&block)
    server = TCPServer.new("127.0.0.1", 0)
    @thread = Thread.new do
      client = server.accept
      block.call(client)
    rescue SystemCallError, IOError
      nil
    ensure
      client&.close
      server.close
    end
    "http://127.0.0.1:#{server.addr[1]}/"
  end

  def test_star_and_read_state_are_independent
    @store.save_entry(entry)
    reader = Dubhe::Reader.new(store: @store)

    assert_equal entry, reader.star(entry)
    assert_equal [true, :unread], [@store.entry("id").starred?, @store.entry("id").state]
    assert_equal entry, reader.mark_read(entry)
    assert_equal [true, true], [@store.entry("id").starred?, @store.entry("id").read?]
    reader.star(entry, starred: false)
    assert_equal [false, true], [@store.entry("id").starred?, @store.entry("id").read?]
    assert_equal ["ruby"], @store.entry("id").tags
  end

  def test_store_reads_a_star_that_an_earlier_version_saved
    @store.save_entry(entry)
    @store.update_state("id", state: :starred)

    assert_predicate @store.entry("id"), :starred?
    Dubhe::Reader.new(store: @store).star(entry, starred: false)
    refute_predicate @store.entry("id"), :starred?
  end

  def test_store_keeps_body_details_and_encoding
    @store.save_body("id", body("古い"))
    @store.save_body("id", body("日本", kind: :text, base_url: "https://example.test/", attachments: ["a.pdf"], headers: {"blocked_count" => 1}))
    loaded = @store.body("id")

    assert_equal [:text, "日本", "https://example.test/", ["a.pdf"], {"blocked_count" => 1}],
      [loaded.kind, loaded.content, loaded.base_url, loaded.attachments, loaded.headers]
  end

  def test_store_does_not_append_an_unchanged_entry
    3.times { @store.save_entry(entry) }
    @store.save_entry(entry.with(title: "New"))

    assert_equal 2, File.foreach(File.join(@store.root, "index", "entries.jsonl")).count
    assert_equal "New", @store.entry("id").title
  end

  def test_store_saves_the_last_of_several_entries_with_one_id
    index = File.join(@store.root, "index", "entries.jsonl")
    @store.save_entry(entry("a", title: "old"))
    @store.save_entries([entry("a", title: "new"), entry("b"), entry("a", title: "old")])
    assert_equal "old", @store.entry("a").title
    @store.save_entries([entry("a", title: "new"), entry("b")])

    assert_equal %w[new T], Dubhe::Store.new(root: @store.root).entries.map(&:title)
    assert_equal 3, File.foreach(index).count
    assert_nil @store.entry("missing")
  end

  def test_store_survives_a_torn_line_and_sees_other_writers
    @store.save_entry(entry("a"))
    File.open(File.join(@store.root, "index", "entries.jsonl"), "ab") { |file| file.write('{"id":"torn') }
    @store.save_entry(entry("b"))
    other = Dubhe::Store.new(root: @store.root)
    other.save_entry(entry("c"))
    assert_equal %w[a b c], @store.entries.map(&:id)

    other.compact!
    @store.save_entry(entry("d"))
    assert_equal %w[a b c d], other.entries.map(&:id)
  end

  def test_store_accepts_text_that_is_not_utf8
    @store.save_entry(entry(title: "\xE6\x97\xA5\xFF".b))

    assert_equal "日\uFFFD", @store.entry("id").title
  end

  def test_feed_refresh_returns_stored_state_and_clears_errors
    source = feeds(rss("<p>x</p>"))
    first = source.refresh(force: true).first
    @store.update_state(first.id, state: :read)
    assert_predicate source.refresh(force: true).first, :read?

    fetcher = FakeFetcher.new(rss("x"), status: 500)
    source = Dubhe::Sources::Feeds.new(store: @store, fetcher: fetcher)
    source.refresh(force: true)
    assert_equal 1, source.last_errors.length
    fetcher.instance_variable_set(:@status, 200)
    source.refresh(force: true)
    assert_empty source.last_errors
  end

  def test_a_page_that_is_not_a_feed_is_a_failure
    source = feeds("<html><body>Sign in</body></html>", headers: {"etag" => "v1"})
    source.refresh(force: true)

    assert_equal 1, source.last_errors.length
    assert_equal [1, nil], [source.subscriptions.first.failures, source.subscriptions.first.etag]
  end

  def test_feed_enclosures_survive_a_restart
    entry = feeds(rss("a", '<enclosure url="https://example.test/a.mp3" type="audio/mpeg" length="3"/>')).refresh(force: true).first
    stored = Dubhe::Sources::Feeds.new(store: @store).fetch_body(entry)

    assert_equal ["https://example.test/a.mp3"], stored.attachments.map(&:url)
    assert_equal "https://example.test/one", stored.base_url
  end

  def test_an_unreadable_subscription_file_is_kept
    path = File.join(@store.root, "sources.jsonc")
    File.write(path, "[{broken")
    Dubhe::Sources::Feeds.new(store: @store).add("https://example.test/")

    assert_equal "[{broken", File.read("#{path}.bak")
  end

  def test_docs_finds_files_below_unusual_roots
    assert_equal 1, docs({"a.md" => "# A", ".git/b.md" => "x"}, directory: ".notes").refresh.length
    assert_equal 1, docs({"a.md" => "# A"}, directory: "n [2026]").refresh.length
  end

  def test_docs_skips_links_out_of_the_root_and_removed_files
    source = docs({"a.md" => "# A", "b.html" => "<title>Real &amp; T</title><p>x"})
    begin
      File.symlink(__FILE__, File.join(source.root, "z.md"))
    rescue NotImplementedError, SystemCallError
      nil
    end
    assert_equal ["A", "Real & T"], source.refresh.map(&:title)

    File.delete(File.join(source.root, "a.md"))
    assert_equal ["Real & T"], source.entries.map(&:title)
  end

  def test_render_numbers_lists_and_aligns_wide_characters
    text = ->(html) { Dubhe::Render.call(Jabbah.parse(html)) }
    assert_equal "3. a\n9. b\n10. c", text.call('<ol start="3"><li>a</li><li value="9">b</li><li>c</li></ol>').gsub(/\n+/, "\n")
    assert_equal "• a", text.call('<ul><li value="9">a</li></ul>')
    assert_equal "| 名前 | n  |\n| a    | 東 |", text.call("<table><tr><th>名前</th><th>n</th></tr><tr><td>a</td><td>東</td></tr></table>")
  end

  def test_docs_formats_markdown
    source = docs({"a.md" => <<~MARKDOWN})
      # Notes #
      Some *soft* and **strong** `a < b` text.
      ```
      <code>
      ```
      - one
        continued
      - [two](https://example.test/a_(b)_c)

      3. three
      > quoted

      ####### seven
      [bad](javascript:x) \\*plain\\*
    MARKDOWN
    html = source.fetch_body(source.refresh.first).content

    ["<h1>Notes</h1><p>Some <em>soft</em> and <strong>strong</strong> <code>a &lt; b</code> text.</p>",
      "<pre><code>&lt;code&gt;\n</code></pre>", "<ul><li>one continued</li><li><a href=\"https://example.test/a_(b)_c\"",
      "<li>three</li></ol><blockquote><p>quoted</p></blockquote>", "<p>####### seven", "*plain*"]
      .each { |expected| assert_includes html, expected }
    refute_includes html, "javascript"
    [2, 3].each { |number| assert_includes Dubhe::Markdown.to_html("#{number}. item"), %(<ol start="#{number}">) }
    assert_includes Dubhe::Markdown.to_html("1. one"), "<ol><li>"
  end

  def test_docs_formats_tables_references_and_raw_html
    source = docs({"a.md" => <<~MARKDOWN})
      ---
      title: "Named here"
      ---
      Setext
      ======
      | Name | Size |
      |------|-----:|
      | `a` \\| c | **1** |

      - [x] done
      - [ ] open

        second paragraph

      See [the page][p], https://example.test/bare, and a note[^1].
      ![A *fine* & [good](x) picture](https://example.test/b.png)
      Hard  
      break
      <!-- hidden -->
      <p align="center" onclick="x()"><img src="https://example.test/i.png" alt="logo"></p>
      <script>alert(1)</script>

      [p]: https://example.test/page "Title"
      [^1]: The note.
    MARKDOWN
    entry = source.refresh.first
    html = source.fetch_body(entry).content

    assert_equal "Named here", entry.title
    ["<h1>Setext</h1>", "<th>Name</th><th>Size</th>", "<strong>1</strong>", "<td><code>a</code> | c</td>", "<li><p>☑ done</p>", "<p>☐ open</p>", "<p>second paragraph</p>",
      "href=\"https://example.test/page\"", "href=\"https://example.test/bare\"", "note[1]", "Hard<br>break", "alt=\"logo\"",
      "[1] The note.", "alt=\"A fine &amp; good picture\""].each { |expected| assert_includes html, expected }
    %w[onclick <script hidden title:].each { |unwanted| refute_includes html, unwanted }
    assert_includes Dubhe::Render.call(Jabbah.parse(html)), "| Name"
  end

  def test_docs_takes_the_title_from_a_heading_and_not_from_code
    source = docs({"a.md" => "```\n# comment\n```\n\n# The *real* `one`\n"})

    assert_equal "The real one", source.refresh.first.title
  end

  def test_docs_reads_markdown_that_is_not_utf8
    source = docs({"a.md" => "# na\xEFve\n".b})

    assert_equal "na\uFFFDve", source.refresh.first.title
  end

  def test_mail_embeds_inline_images_by_exact_identifier
    source = mail("Content-Type: multipart/related; boundary=b\n\n--b\nContent-Type: text/html\n\n" \
      "<img src='cid:Logo@X'><img src='cid:logo@xy'><img src='cid:Logo%40X' alt='escaped'><img src='cid:5%x' alt='percent'>\n--b\nContent-Type: image/png\nContent-ID: <Logo@X>\n" \
      "Content-Transfer-Encoding: base64\n\niVBORw0KGgo=\n--b\nContent-Type: image/gif\nContent-ID: <5%x>\n\nGIF\n--b--\n")
    html = source.fetch_body(source.refresh.first).content

    assert_includes html, "data:image/png;base64,iVBORw0KGgo=\""
    assert_includes html, "cid:logo@xy"
    assert_equal 2, html.scan("data:image/png").length
    assert_includes html, "data:image/gif"
  end

  def test_mail_reads_a_spool_and_links_replies
    entries = mail(<<~MBOX, name: "INBOX").refresh
      From a@example.test Mon Jan  1 00:00:00 2024
      Message-ID: <1@example.test>

      x

      From a@example.test Mon Jan  1 00:00:00 2024
      Message-ID: <2@example.test>
      References: <0@example.test> <1@example.test>

      y

      From a@example.test Mon Jan  1 00:00:00 2024
      Message-ID: <3@example.test>
      In-Reply-To: <2@example.test>

      z

      From a@example.test Mon Jan  1 00:00:00 2024
      Message-ID: <4@example.test>
      References: <0@example.test>

      z
    MBOX

    assert_equal [nil, entries[0].id, entries[1].id, nil], entries.map(&:parent_id)
    assert_empty mail("", name: "empty.mbox").refresh
  end

  def test_mail_names_the_sender_and_joins_flowed_lines
    source = mail("From: Ann <ann@example.test>, bob@example.test\nContent-Type: text/plain; format=flowed\n\none \ntwo\n")
    entry = source.entries.first
    assert_equal "ann@example.test, bob@example.test", entry.author
    [source, Dubhe::Sources::Mail.new(path: File.join(@root, "message.eml"), store: @store)].each do |current|
      assert_equal "one two", current.fetch_body(entry).content.strip
    end
    File.binwrite(File.join(@root, "message.eml"), "From: eve@example.test\n\nx")
    assert_equal [entry.author], source.entries.map(&:author)
    assert_equal "one two", Dubhe::Reader.new(sources: [source], store: @store).open(entry).content.strip
  end

  def test_search_matches_japanese_text
    source = mail("Subject: x\nContent-Type: text/plain; charset=utf-8\n\n本文です")
    source.refresh

    assert_equal 1, Dubhe::Reader.new(sources: [source], store: @store).search("本文").length
  end

  def test_search_matches_words_and_not_markup
    source = docs({})
    @store.save_entry(entry(source_id: source.id, title: "Ruby news", summary: "<p class=\"lead\">In short</p>", tags: ["release"]))
    @store.save_body("id", body("<p>Per<b>form</b>ance &amp;\nspeed</p><p>Done</p>"))
    source.define_singleton_method(:entries) { |**| @store.entries }
    reader = Dubhe::Reader.new(sources: [source], store: @store)
    found = ->(query) { reader.search(query).length == 1 }

    ["performance ruby", "RELEASE", "\"performance & speed\"", "short done", ""].each { |query| assert found.(query), query }
    ["lead", "class", "speeddone", "\"speed performance\"", "ruby missing"].each { |query| refute found.(query), query }
  end

  def test_renderer_separates_text_from_markup
    assert_equal "&lt;b&gt;", render("<p>&amp;lt;b&amp;gt;</p>")
    assert_equal "a b\n\n• x\n\n3. n\n4. m\n[Pic]",
      render("<html><head><title>T</title></head><body><p>a\n   b</p>\n <ul>\n <li>x</li>\n </ul>" \
        "<ol start='3'><li>n</li><li>m</li></ol><img src='x' alt='Pic'></body></html>")
    assert_equal "| a b | c |", render("<table><tr><td>a\n b</td><td>c</td></tr></table>")
  end

  def test_renderer_shows_link_addresses_on_request
    html = '<a href="https://example.test/">Site</a> <a href="#top">Top</a>'

    assert_equal "Site Top", render(html)
    assert_equal "Site <https://example.test/> Top", render(html, links: true)
  end

  def test_fetch_stops_at_the_size_limit
    sent = 0
    url = serve do |client|
      client.gets
      client.write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
      200.times { sent += client.write("x" * 100_000) }
    end

    error = assert_raises(Dubhe::Error) { Dubhe::Fetch::Client.new(max_bytes: 1000).get(url) }
    assert_includes error.message, "size limit"
    @thread.join
    assert_operator sent, :<, 20_000_000
  end

  def test_fetch_reports_protocol_failures_as_dubhe_errors
    url = serve { |client| client.gets; client.write("garbage\r\n\r\n") }

    assert_raises(Dubhe::Error) { Dubhe::Fetch::Client.new.get(url) }
    assert_raises(Dubhe::Error) { Dubhe::Fetch::Client.new.get("http://a b/") }
  end

  def test_fetch_follows_redirects_and_sends_the_same_headers
    server = TCPServer.new("127.0.0.1", 0)
    requests = []
    thread = Thread.new do
      loop do
        client = server.accept
        lines = []
        while (line = client.gets&.chomp) && !line.empty?
          lines << line
        end
        requests << lines
        client.write(case lines.first
                     when /start/ then "HTTP/1.1 302 Found\r\nLocation: next?a=1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                     when /loop/ then "HTTP/1.1 301 Moved\r\nLocation: /dir/loop\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                     when /lost/ then "HTTP/1.1 307 Lost\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                     else "HTTP/1.1 404 No\r\nX-Test: yes\r\nContent-Length: 2\r\nConnection: close\r\n\r\nhi"
                     end)
        client.close
      end
    rescue IOError, SystemCallError
      nil
    end
    base = "http://127.0.0.1:#{server.addr[1]}/dir"
    client = Dubhe::Fetch::Client.new(user_agent: "Test")

    response = client.get("#{base}/start", headers: {"If-None-Match" => "x", "If-Modified-Since" => nil, "X-Empty" => ""})
    assert_equal [404, "hi", "yes", "#{base}/next?a=1"], [response.status, response.body, response.headers["x-test"], response.uri]
    assert_equal ["GET /dir/start HTTP/1.1", "GET /dir/next?a=1 HTTP/1.1"], requests.map(&:first)
    requests.each do |lines|
      assert_includes lines, "User-Agent: Test"
      assert_includes lines, "If-None-Match: x"
      assert_match(/rss.*atom/, lines.grep(/\AAccept: /).first)
      assert_empty lines.grep(/\A(?:If-Modified-Since|X-Empty)/i)
    end

    requests.clear
    assert_match(/too many redirects/, assert_raises(Dubhe::Error) { client.get("#{base}/loop") }.message)
    assert_equal 6, requests.length
    assert_match(/without location/, assert_raises(Dubhe::Error) { client.get("#{base}/lost") }.message)
  ensure
    server&.close
    thread&.join
  end

  def test_fetch_rejects_addresses_without_a_web_server
    client = Dubhe::Fetch::Client.new
    ["ftp://example.test/", "file:///etc/hosts", ""].each { |url| assert_match(/only HTTP/, assert_raises(Dubhe::Error) { client.get(url) }.message) }
    ["http:feed", "https:///feed", "http://"].each { |url| assert_match(/no host/, assert_raises(Dubhe::Error) { client.get(url) }.message) }
  end

  def test_reader_goes_back_and_forward_and_forgets_what_was_ahead
    source = docs({"a.html" => "A", "b.html" => "B", "c.html" => "C"})
    reader = Dubhe::Reader.new(store: @store)
    assert_same source, reader.add_source(source)
    a, b, c = reader.refresh.sort_by(&:title)
    read = ->(body) { body && [Jabbah.parse(body.content).text.strip, reader.current_entry.title] }

    assert_nil reader.forward
    assert_equal %w[A a], read.call(reader.open(a))
    assert_equal %w[B b], read.call(reader.open(b))
    assert_nil reader.forward
    assert_equal %w[A a], read.call(reader.back)
    assert_nil reader.back
    assert_equal %w[B b], read.call(reader.forward)
    reader.back
    assert_equal %w[C c], read.call(reader.open(c))
    assert_nil reader.forward
    assert_equal %w[A a], read.call(reader.back)
    assert_raises(Dubhe::Error) { reader.open(entry(source_id: "missing")) }
    assert_equal a, reader.current_entry
  end

  def test_reader_lists_the_entries_of_one_source_or_all_newest_first
    dated = Class.new do
      include Dubhe::Source
      attr_reader :id
      define_method(:initialize) { |id, entries| @id, @entries = id, entries }
      define_method(:entries) { |filter: nil| filter ? @entries.select(&filter) : @entries }
    end
    old, new = [2020, 2022].map { |year| entry("e#{year}", published_at: Time.utc(year)) }
    updated = entry("updated", published_at: Time.utc(2019), updated_at: Time.utc(2021))
    undated = entry("undated")
    reader = Dubhe::Reader.new(sources: [dated.new("x", [undated, old, updated]), dated.new("y", [new])], store: @store)

    assert_equal [new, updated, old, undated], reader.entries
    assert_equal [updated, old, undated], reader.entries(source_id: "x")
    assert_equal [old], reader.entries(source_id: "x", filter: ->(entry) { entry == old })
    assert_empty reader.entries(source_id: "z")
  end

  def test_opml_keeps_titles_groups_and_sites
    source = Dubhe::Sources::Feeds.new(store: @store)
    source.import_opml('<opml><body><outline text="G"><outline text="A" xmlUrl="https://a.test/f" htmlUrl="https://a.test/"/></outline>' \
      '<outline text="B" xmlUrl="https://b.test/f"/></body></opml>')
    details = ->(feeds) { feeds.subscriptions.map { |feed| [feed.title, feed.url, feed.site_url, feed.group] }.sort }
    expected = [["A", "https://a.test/f", "https://a.test/", "G"], ["B", "https://b.test/f", nil, nil]]
    assert_equal expected, details.call(source)

    copy = Dubhe::Sources::Feeds.new(store: Dubhe::Store.new(root: File.join(@root, "copy")))
    copy.import_opml(source.export_opml)
    assert_equal expected, details.call(copy)
    refute copy.remove("https://c.test/f")
  end

  def test_sources_name_themselves
    sources = [feeds(""), docs({"a.md" => ""}), mail("Subject: S\n\nB")]

    assert_equal [%w[Feeds rss], %w[notes folder], %w[message.eml mail]], sources.map { |source| [source.title, source.icon] }
    assert_equal 3, sources.map(&:id).uniq.length
    assert_equal [true, false], %i[search fly].map { |capability| sources.map { |source| source.supports?(capability) }.uniq }.map(&:first)
  end

  def test_policy_names_the_addresses_that_leave_the_reader
    policy = Dubhe::Policy.new

    assert(["http://a.test", "HTTPS://a.test", "mailto:a@b.test"].all? { |url| policy.external_url?(url) })
    assert(["#top", "a/b.html", "javascript:x", "file:///a", "http://[", nil].none? { |url| policy.external_url?(url) })
  end

  def test_store_lives_in_the_data_directory_of_the_user
    saved = ENV.to_h.slice("XDG_DATA_HOME", "HOME")
    ENV["XDG_DATA_HOME"] = File.join(@root, "xdg")
    assert_equal File.join(@root, "xdg", "dubhe"), Dubhe::Store.new.root
    ENV["XDG_DATA_HOME"] = ""
    ENV["HOME"] = @root
    assert_equal File.join(@root, ".local", "share", "dubhe"), Dubhe::Store.new.root
  ensure
    %w[XDG_DATA_HOME HOME].each { |name| ENV[name] = saved[name] }
  end

  def test_store_leaves_out_deleted_entries_and_compacts_its_files
    @store.save_entries([entry("a"), entry("b", title: "old"), entry("b")])
    @store.save_entry(entry("b", title: "new"))
    %i[read unread read].each { |state| @store.update_state("b", state: state) }
    @store.delete_entries(["a"])
    assert_equal ["b"], @store.entries.map(&:id)

    assert_same @store, @store.compact!
    assert_equal [1, 1], %w[entries state].map { |name| File.foreach(File.join(@store.root, "index", "#{name}.jsonl")).count }
    assert_equal [["new", :read]], @store.entries.map { |value| [value.title, value.state] }
  end

  def test_store_follows_a_file_that_another_writer_replaced
    3.times { |number| @store.save_entry(entry("a", title: "title #{number}")) }
    assert_equal 1, @store.entries.length
    other = Dubhe::Store.new(root: @store.root)
    other.compact!
    other.save_entries(("b".."k").map { |id| entry(id) })
    assert_equal ("a".."k").to_a, @store.entries.map(&:id)
  end

  def test_store_reads_a_line_that_is_still_being_written
    path = File.join(@store.root, "index", "entries.jsonl")
    line = JSON.generate({"id" => "a", "source_id" => "s", "title" => "T"}) + "\n"
    File.binwrite(path, line.byteslice(0, 9))
    assert_empty @store.entries
    File.open(path, "ab") { |file| file.write(line.byteslice(9..)) }
    assert_equal ["a"], @store.entries.map(&:id)
    %w[b c d].each do |id|
      @store.save_entry(entry(id))
      assert_equal id, @store.entries.last.id
    end
  end

  def test_store_hands_out_copies_and_finds_bodies_of_earlier_versions
    @store.save_entry(entry)
    @store.entry("id").title << " changed"
    assert_equal "T", @store.entry("id").title

    @store.save_body("id", body("x", attachments: ["a.pdf", :b]))
    assert_equal ["a.pdf", "b"], @store.body("id").attachments
    digest = Digest::SHA256.hexdigest("id")
    assert_path_exists File.join(@store.root, "bodies", digest[0, 2], digest[2, 2], "#{digest}.html")
  end

  def test_docs_lists_pages_without_a_refresh
    source = docs({"a.md" => "# A\n\nwords", "sub/b.md" => "# B", "c.txt" => "x", "node_modules/d.md" => "x", "e.md/f.txt" => "x"})
    entries = source.entries
    assert_equal ["A", "B"], entries.map(&:title)
    assert_equal [nil, "#{source.id}:sub"], entries.map(&:parent_id)
    assert_equal ["A"], Dubhe::Reader.new(sources: [source], store: @store).search("words").map(&:title)
    path = File.join(source.root, "a.md")
    assert_equal [File.realpath(path)] * 2, [source.resolve(path), source.resolve("file://#{path}")]
    File.write(File.join(source.root, "new.md"), "# New")
    assert_equal ["A", "B"], source.entries.map(&:title)
  end

  def test_search_finds_entries_whose_body_is_not_stored
    source = feeds("")
    @store.save_entry(entry(source_id: source.id, title: "Ruby news"))
    assert_equal [1, 0], ["ruby", "missing"].map { |query| Dubhe::Reader.new(sources: [source], store: @store).search(query).length }
  end

  def test_renderer_keeps_spaces_between_words_and_drops_those_beside_blocks
    assert_equal "x\n\na b c", render("<div><p>x</p><p><b>a</b> <i>b</i> c</p></div>")
    assert_equal "x\na b c", render("<div><p>x</p><b>a</b> <i>b</i> c</div>")
    assert_equal "x\nb", render("<div><p>x</p> b</div>")
    assert_equal "1. a", render("<ol><li>a</li></ol>")
    assert_equal "| a |", render("<table><tr><script>x</script><td>a</td></tr></table>")
  end

  def test_fetch_accepts_a_body_of_exactly_the_limit_and_gives_up_on_a_silent_server
    url = serve { |client| client.gets; client.write("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n12345") }
    assert_equal "12345", Dubhe::Fetch::Client.new(max_bytes: 5).get(url).body
    @thread.join
    url = serve { |client| client.read }
    assert_raises(Dubhe::Error) { Dubhe::Fetch::Client.new(read_timeout: 0.1).get(url) }
  end

  def test_mail_limits_the_total_size_of_embedded_images
    source = mail("Content-Type: multipart/related; boundary=b\n\n--b\nContent-Type: text/html\n\n" \
      "<img src='cid:a'><img src='cid:a'>\n--b\nContent-Type: image/png\nContent-ID: <a>\n\n#{"x" * (17 << 20)}\n--b--\n")
    html = source.fetch_body(source.refresh.first).content

    assert_equal [1, 1], [html.scan("data:image/png").length, html.scan("cid:a").length]
  end
end
