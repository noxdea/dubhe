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

    reader.star(entry)
    assert_equal [true, :unread], [@store.entry("id").starred?, @store.entry("id").state]
    reader.mark_read(entry)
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
    assert_includes Dubhe::Markdown.to_html("3. three"), %(<ol start="3">)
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
      "<img src='cid:Logo@X'><img src='cid:logo@xy'>\n--b\nContent-Type: image/png\nContent-ID: <Logo@X>\n" \
      "Content-Transfer-Encoding: base64\n\niVBORw0KGgo=\n--b--\n")
    html = source.fetch_body(source.refresh.first).content

    assert_includes html, "data:image/png;base64,iVBORw0KGgo=\""
    assert_includes html, "cid:logo@xy"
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
    MBOX

    assert_equal [nil, entries.first.id], entries.map(&:parent_id)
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
end
