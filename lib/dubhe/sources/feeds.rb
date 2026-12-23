# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "time"
require "uri"
require "iklil"
require "jabbah"

module Dubhe
  module Sources
    class Feeds
      include Source

      MAX_DISCOVERED = 5

      attr_reader :last_errors

      def initialize(subscriptions: nil, store: Store.new, fetcher: Fetch::Client.new,
                     policy: Policy.new(profile: :feed), interval: 3600, clock: -> { Time.now })
        @store = store
        @fetcher = fetcher
        @policy = policy
        @interval = interval
        @clock = clock
        @subscriptions_path = File.join(@store.root, "sources.jsonc")
        values = subscriptions.nil? ? load_subscriptions : subscriptions
        @subscriptions = Array(values).map { |value| normalize_subscription(value) }
        @raw_entries = {}
        @last_errors = {}
      end

      def id = "feeds"
      def title = "Feeds"
      def icon = "rss"

      def add(url, title: nil, site_url: nil, group: nil)
        normalized = url.to_s.strip
        existing = @subscriptions.find { |subscription| subscription.url == normalized }
        return existing if existing

        subscription = Subscription.new(id: Digest::SHA256.hexdigest(normalized), title: title || normalized,
          url: normalized, site_url: site_url, group: group, etag: nil, last_modified: nil,
          interval: @interval, next_refresh_at: nil, failures: 0)
        @subscriptions << subscription
        persist_subscriptions
        subscription
      end

      # Adds the feed at an address that a person typed. The address of a web page
      # stands for the first readable feed that the page links to.
      def subscribe(address, group: nil)
        url = address.to_s.strip.sub(%r{\Afeed:(?://)?(?=https?:)}i, "").sub(%r{\Afeed://}i, "https://")
        url = "https://#{url}" unless url.match?(%r{\A[a-z][a-z0-9+.-]*://}i)
        response = download(url)
        url, feed = begin
          [url, read_feed(response, url)]
        rescue Error => error
          discovered_feed(response, url) || raise(Error, "no feed found at #{url}: #{error.message}")
        end
        add(url, title: feed.title, site_url: feed.site_url, group: group)
      end

      # Changes the title or the group. A nil group takes the feed out of its group, and
      # a nil title brings back the title of the feed at the next refresh.
      def update(id_or_url, **changes)
        unknown = changes.keys - %i[title group]
        raise ArgumentError, "unknown keywords: #{unknown.join(", ")}" unless unknown.empty?

        index = @subscriptions.index { |subscription| identified?(subscription, id_or_url) }
        return unless index

        changes = changes.merge(title: @subscriptions[index].url) if changes.key?(:title) && changes[:title].nil?
        @subscriptions[index] = @subscriptions[index].with(**changes)
        persist_subscriptions
        @subscriptions[index]
      end

      # Stored entries stay unless entries: true.
      def remove(id_or_url, entries: false)
        removed, @subscriptions = @subscriptions.partition { |subscription| identified?(subscription, id_or_url) }
        return false if removed.empty?

        persist_subscriptions
        removed.each { |subscription| delete_entries(self.entries(subscription: subscription), remember: false) } if entries
        true
      end

      def subscriptions = @subscriptions.dup

      def refresh(force: false)
        refreshed = []
        now = @clock.call
        @subscriptions = @subscriptions.map do |subscription|
          next subscription if !force && subscription.next_refresh_at && subscription.next_refresh_at > now

          begin
            headers = {"If-None-Match" => subscription.etag, "If-Modified-Since" => subscription.last_modified}
            response = download(subscription.url, headers: headers)
            if response.status == 304
              refreshed.concat(entries(subscription: subscription).select { |entry| entry.updated_at && entry.updated_at >= now - subscription.interval })
              @last_errors.delete(subscription.id)
              next schedule(subscription, now: now, failures: 0)
            end

            feed = read_feed(response, subscription.url)
            received = feed.entries.filter_map do |raw_entry|
              entry = convert_entry(subscription, raw_entry)
              next if @store.deleted?(entry.id)

              @raw_entries[entry.id] = raw_entry unless article?(entry)
              entry
            end
            @store.save_entries(received)
            received.each { |entry| @store.save_body(entry.id, fetch_body(entry)) if @raw_entries.key?(entry.id) }
            refreshed.concat(received.map { |entry| @store.entry(entry.id) })
            @last_errors.delete(subscription.id)
            # A title that a person or an OPML file chose stays.
            title = subscription.title == subscription.url ? feed.title : subscription.title
            schedule(subscription, now: now, failures: 0, title: title, site_url: feed.site_url,
              etag: response.headers["etag"], last_modified: response.headers["last-modified"])
          rescue StandardError => error
            @last_errors[subscription.id] = error
            schedule(subscription, now: now, failures: subscription.failures + 1)
          end
        end
        persist_subscriptions
        refreshed
      end

      def entries(filter: nil, subscription: nil)
        prefix = "#{subscription.respond_to?(:id) ? subscription.id : subscription}:" if subscription
        result = @store.entries(source_id: id, prefix: prefix)
        return result unless filter

        result.select { |entry| filter.call(entry) }
      end

      # The number of unread entries for each subscription id that has any.
      def unread_counts
        entries.reject(&:read?).map { |entry| entry.id[/\A[^:]+/] }.tally
      end

      # Deletes read entries dated before a time, and returns them. Starred entries and
      # entries without a date stay. A deleted entry does not return while its feed
      # still lists it.
      def prune(before:, unread: false)
        old = entries.select do |entry|
          date = entry.updated_at || entry.published_at
          date && date < before && !entry.starred? && (unread || entry.read?)
        end
        delete_entries(old, remember: true)
      end

      def fetch_body(entry)
        source = @raw_entries[entry.id]
        if source.nil?
          stored = @store.body(entry.id)
          return restore_enclosures(stored) if stored
          return Body.new(kind: :text, content: entry.summary.to_s, base_url: entry.url, attachments: [], headers: {})
        end
        content = source.content.to_s
        if source.html?
          result = @policy.apply(content, base_url: entry.url)
          Body.new(kind: :html, content: result.html, base_url: entry.url, attachments: source.enclosures, headers: {"blocked_count" => result.blocked_count})
        else
          Body.new(kind: :text, content: content, base_url: entry.url, attachments: source.enclosures, headers: {})
        end
      end

      # Replaces the body with the article on the page that the entry links to, for feeds
      # that carry only a summary. Later refreshes keep the article.
      def fetch_article(entry)
        response = download(entry.url)
        type = response.headers["content-type"].to_s
        raise Error, "not a web page: #{type}" unless type.empty? || type.match?(/html/i)

        article = Jabbah::Extract.article(response.body)
        raise Error, "no article found at #{entry.url}" unless article

        base_url = response.uri || entry.url
        result = @policy.apply(article[:content].to_html, base_url: base_url)
        body = Body.new(kind: :html, content: result.html, base_url: base_url, attachments: fetch_body(entry).attachments,
          headers: {"blocked_count" => result.blocked_count, "article" => true})
        @raw_entries.delete(entry.id)
        @store.save_body(entry.id, body)
        body
      end

      def supports?(capability)
        %i[refresh search unread].include?(capability)
      end

      def import_opml(bytes)
        Iklil.parse_opml(bytes).each { |subscription| add(subscription.xml_url, title: subscription.title, site_url: subscription.html_url,
          group: (subscription.group if subscription.respond_to?(:group))) }
      end

      def export_opml(title: "Dubhe subscriptions")
        Iklil.render_opml(@subscriptions.map { |subscription| {title: subscription.title, xml_url: subscription.url,
          html_url: subscription.site_url, category: subscription.group} }, title: title)
      end

      def self.discover(html, base_url: nil)
        document = html.is_a?(Jabbah::Document) ? html : Jabbah.parse(html)
        document.search("link").filter_map do |link|
          rel = link["rel"].to_s.split.map(&:downcase)
          type = link["type"].to_s.downcase
          next unless rel.include?("alternate") && %w[application/rss+xml application/atom+xml application/feed+json application/json].include?(type)

          href = link["href"]
          next unless href && !href.empty?
          base_url ? URI.join(base_url, href).to_s : href
        rescue URI::InvalidURIError
          nil
        end.uniq
      end

      private

      def identified?(subscription, id_or_url)
        [subscription.id, subscription.url].include?(id_or_url.to_s)
      end

      def article?(entry)
        @store.body(entry.id)&.headers&.key?("article")
      end

      def download(url, headers: {})
        response = @fetcher.get(url, headers: headers)
        return response if response.status == 304 || response.status.between?(200, 299)

        raise Error, "server returned HTTP #{response.status}"
      end

      def read_feed(response, url)
        feed = Iklil.parse(response.body, base_url: response.uri || url)
        problem = feed.diagnostics.find { |diagnostic| diagnostic.severity == :error } if feed.entries.empty?
        raise Error, "feed could not be read: #{problem.message}" if problem

        feed
      end

      # Pages also announce JSON that is not a feed, so each candidate is read.
      def discovered_feed(page, url)
        self.class.discover(page.body, base_url: page.uri || url).first(MAX_DISCOVERED).each do |candidate|
          return [candidate, read_feed(download(candidate), candidate)]
        rescue Error
          next
        end
        nil
      end

      def delete_entries(entries, remember:)
        ids = entries.map(&:id)
        @store.delete_entries(ids, remember: remember)
        ids.each { |entry_id| @raw_entries.delete(entry_id) }
        entries
      end

      def restore_enclosures(body)
        members = Iklil::Enclosure.members
        body.with(attachments: body.attachments.map do |item|
          item.is_a?(Hash) ? Iklil::Enclosure.new(**members.to_h { |name| [name, item[name.to_s]] }) : item
        end)
      end

      def normalize_subscription(value)
        return value if value.is_a?(Subscription)

        url = value[:url] || value["url"]
        title = value[:title] || value["title"] || url
        Subscription.new(id: Digest::SHA256.hexdigest(url.to_s), title: title, url: url.to_s,
          site_url: value[:site_url] || value["site_url"], group: value[:group] || value["group"],
          etag: value[:etag] || value["etag"], last_modified: value[:last_modified] || value["last_modified"],
          interval: value[:interval] || value["interval"] || @interval,
          next_refresh_at: parse_time(value[:next_refresh_at] || value["next_refresh_at"]),
          failures: value[:failures] || value["failures"] || 0)
      end

      def load_subscriptions
        return [] unless File.file?(@subscriptions_path)

        records = JSON.parse(File.read(@subscriptions_path))
        records.is_a?(Array) ? records.select { |value| value.is_a?(Hash) } : []
      rescue JSON::ParserError
        # The next change rewrites the file, so keep what could not be read.
        FileUtils.cp(@subscriptions_path, "#{@subscriptions_path}.bak")
        []
      rescue SystemCallError
        []
      end

      def persist_subscriptions
        FileUtils.mkdir_p(File.dirname(@subscriptions_path))
        temporary = "#{@subscriptions_path}.tmp-#{Process.pid}"
        records = @subscriptions.map { |subscription| subscription.to_h.merge(next_refresh_at: subscription.next_refresh_at&.iso8601) }
        File.write(temporary, JSON.pretty_generate(records) << "\n")
        File.rename(temporary, @subscriptions_path)
      ensure
        File.delete(temporary) if temporary && File.file?(temporary)
      end

      def parse_time(value)
        return value if value.nil? || value.is_a?(Time)

        Time.parse(value.to_s)
      rescue ArgumentError
        nil
      end

      def convert_entry(subscription, entry)
        Entry.new(id: "#{subscription.id}:#{entry.id}", source_id: id, title: entry.title.to_s,
          author: Array(entry.authors).join(", "), published_at: entry.published_at, updated_at: entry.updated_at,
          url: entry.url, summary: entry.summary.to_s, tags: Array(entry.categories), state: :unread, parent_id: nil)
      end

      def schedule(subscription, now:, failures:, title: subscription.title, site_url: subscription.site_url,
                   etag: subscription.etag, last_modified: subscription.last_modified)
        delay = failures.zero? ? subscription.interval : [300 * (3**(failures - 1)), 21_600].min
        Subscription.new(id: subscription.id, title: title || subscription.title, url: subscription.url,
          site_url: site_url, group: subscription.group, etag: etag, last_modified: last_modified,
          interval: subscription.interval, next_refresh_at: now + delay, failures: failures)
      end
    end
  end
end
