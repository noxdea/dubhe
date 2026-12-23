# frozen_string_literal: true

require "base64"
require "digest"
require "ukdah"

module Dubhe
  module Sources
    class Mail
      include Source

      MAX_INLINE_BYTES = 32 * 1024 * 1024

      def initialize(path:, store: Store.new, policy: Policy.new(profile: :mail))
        @path = File.expand_path(path.to_s)
        @store = store
        @policy = policy
        @messages = {}
      end

      def id = "mail:#{Digest::SHA256.hexdigest(@path)}"
      def title = File.basename(@path)
      def icon = "mail"

      def refresh
        data = File.binread(@path)
        messages = if File.extname(@path).downcase == ".mbox" || data.start_with?("From ")
                     Ukdah::Mbox.each(data).to_a
                   else
                     [Ukdah::Message.parse(data)]
                   end
        known = messages.filter_map(&:message_id).to_h { |message_id| [message_id, true] }
        entries = messages.map do |message|
          message_id = message.message_id || Digest::SHA256.hexdigest(message.raw.to_s)
          parent = (message.references.reverse + message.in_reply_to).find { |value| known[value] && value != message_id }
          entry = Entry.new(id: "#{id}:#{message_id}", source_id: id, title: message.subject.to_s,
            author: message.from.map { |address| address.respond_to?(:email) ? address.email : address.to_s }.join(", "),
            published_at: message.date, updated_at: message.date, url: nil, summary: message.header("x-snippet"),
            tags: [], state: :unread, parent_id: parent && "#{id}:#{parent}")
          @messages[entry.id] = message
          @store.save_entry(entry)
          @store.save_body(entry.id, fetch_body(entry))
          @store.entry(entry.id)
        end
        entries
      end

      def entries(filter: nil)
        result = @store.entries(source_id: id)
        result = refresh if result.empty?
        filter ? result.select { |entry| filter.call(entry) } : result
      end

      def fetch_body(entry)
        message = @messages[entry.id]
        return @store.body(entry.id) unless message

        if (part = message.html_part)
          result = @policy.apply(embed_inline_parts(message.decoded(part), message.inline_parts))
          Body.new(kind: :html, content: result.html, base_url: nil,
            attachments: message.attachments.map(&:filename).compact, headers: {"blocked_count" => result.blocked_count})
        elsif (part = message.text_part)
          # Ukdah 0.1 has no Message#text, and then keeps the line breaks of format=flowed.
          Body.new(kind: :text, content: message.respond_to?(:text) ? message.text : message.decoded(part), base_url: nil,
            attachments: message.attachments.map(&:filename).compact, headers: {})
        else
          Body.new(kind: :text, content: "", base_url: nil,
            attachments: message.attachments.map(&:filename).compact, headers: {})
        end
      end

      def supports?(capability)
        %i[refresh search unread].include?(capability)
      end

      private

      def embed_inline_parts(html, parts)
        # One part can be referenced many times, so the embedded size needs its own limit.
        remaining = MAX_INLINE_BYTES
        html.gsub(/\bcid:([^"'\s<>)]+)/i) do |reference|
          part = parts[Regexp.last_match(1).downcase] || parts[URI.decode_uri_component(Regexp.last_match(1)).downcase]
          next reference unless part && part.body.to_s.bytesize <= remaining

          remaining -= part.body.to_s.bytesize
          "data:#{part.content_type};base64,#{Base64.strict_encode64(part.body.to_s)}"
        rescue ArgumentError
          reference
        end
      end
    end
  end
end
