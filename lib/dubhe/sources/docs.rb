# frozen_string_literal: true

require "digest"
require "pathname"
require "uri"
require "jabbah"

module Dubhe
  module Sources
    class Docs
      include Source

      EXTENSIONS = %w[.html .htm .md .markdown].freeze

      attr_reader :root

      def initialize(root:, store: Store.new, policy: Policy.new(profile: :docs))
        @root = File.expand_path(root.to_s)
        @store = store
        @policy = policy
      end

      def id = "docs:#{Digest::SHA256.hexdigest(@root)}"
      def title = File.basename(@root)
      def icon = "folder"

      def refresh
        entries = files.filter_map do |path|
          resolve(path)
          relative = Pathname.new(path).relative_path_from(Pathname.new(@root)).to_s
          Entry.new(id: "#{id}:#{relative}", source_id: id, title: title_for(path), author: nil,
            published_at: nil, updated_at: File.mtime(path), url: "file://#{path}", summary: nil,
            tags: [], state: :unread, parent_id: parent_id(relative))
        rescue Policy::Denied, SystemCallError
          # A link out of the root, or an unreadable file, does not stop the others.
          nil
        end
        entries.map do |entry|
          @store.save_entry(entry)
          @store.save_body(entry.id, fetch_body(entry))
          @store.entry(entry.id)
        end
      end

      def entries(filter: nil)
        result = @store.entries(source_id: id)
        result = refresh if result.empty?
        result = result.select { |entry| File.file?(entry.url.to_s.delete_prefix("file://")) }
        filter ? result.select { |entry| filter.call(entry) } : result
      end

      def fetch_body(entry)
        path = resolve(entry.url.to_s.sub("file://", ""))
        result = @policy.apply(markdown?(path) ? Markdown.to_html(read_text(path)) : File.binread(path), base_url: nil)
        Body.new(kind: :html, content: result.html, base_url: "file://#{path}", attachments: [], headers: {"blocked_count" => result.blocked_count})
      end

      def resolve(path)
        candidate = path.to_s.start_with?("file://") ? path.to_s.sub("file://", "") : path
        @policy.resolve_local(@root, candidate)
      end

      def supports?(capability)
        %i[refresh search tree unread].include?(capability)
      end

      private

      def files
        Dir.glob("**/*", base: @root).sort.filter_map do |relative|
          path = File.join(@root, relative)
          path if File.file?(path) && EXTENSIONS.include?(File.extname(path).downcase) &&
            relative.split(File::SEPARATOR).none? { |part| part.start_with?(".") || %w[node_modules vendor].include?(part) }
        end
      end

      def markdown?(path)
        %w[.md .markdown].include?(File.extname(path).downcase)
      end

      def title_for(path)
        title = if markdown?(path)
                  read_text(path)[/^#[ \t]+(.*)/, 1]
                else
                  document = Jabbah.parse(File.binread(path))
                  document.at("title")&.text || document.at("h1")&.text
                end
        title = title.to_s.split.join(" ")
        title.empty? ? File.basename(path, File.extname(path)) : title
      end

      def read_text(path)
        File.binread(path).force_encoding(Encoding::UTF_8).delete_prefix("\uFEFF").scrub
      end

      def parent_id(relative)
        directory = File.dirname(relative)
        return nil if directory == "."

        "#{id}:#{directory}"
      end
    end
  end
end
