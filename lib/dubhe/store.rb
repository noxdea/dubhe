# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "time"

module Dubhe
  class Store
    BODY_KINDS = %w[html text markdown].freeze

    attr_reader :root

    def initialize(root: nil)
      data_root = ENV["XDG_DATA_HOME"].to_s.empty? ? File.join(Dir.home, ".local", "share") : ENV["XDG_DATA_HOME"] unless root
      @root = root ? File.expand_path(root.to_s) : File.join(data_root.to_s, "dubhe")
      @index_root = File.join(@root, "index")
      @body_root = File.join(@root, "bodies")
      FileUtils.mkdir_p([@index_root, @body_root])
      @logs = {}
      @lock = Mutex.new
    end

    def save_entry(entry)
      save_entries([entry])
      entry
    end

    def save_entries(entries)
      append("entries.jsonl", Array(entries).map { |entry| serialize_entry(entry) })
      entries
    end

    def entries(source_id: nil, prefix: nil)
      states = latest("state.jsonl")
      latest("entries.jsonl").filter_map do |id, record|
        next if record.key?("deleted") || (source_id && record["source_id"] != source_id)
        next if prefix && !id.start_with?(prefix)

        deserialize_entry(record, states[id])
      end
    end

    def entry(id)
      record = latest_record("entries.jsonl", id)
      deserialize_entry(record, latest_record("state.jsonl", id)) if record && !record.key?("deleted")
    end

    # Deletes entries and their bodies. With remember: true, deleted? is then true for
    # each id, so that a source can leave out what it would otherwise save again.
    def delete_entries(ids, remember: false)
      append("entries.jsonl", ids.map { |id| {"id" => id.to_s, "deleted" => remember} })
      ids.each { |id| FileUtils.rm_f(["json", *BODY_KINDS].map { |kind| "#{body_path(id)}.#{kind}" }) }
    end

    def deleted?(id)
      latest_record("entries.jsonl", id)&.fetch("deleted", false) || false
    end

    def update_state(id, state: nil, starred: nil, tags: nil)
      current = latest_record("state.jsonl", id) || {}
      record = {"id" => id.to_s, "state" => (state || current["state"] || "unread").to_s,
        "starred" => starred.nil? ? current["starred"] : starred,
        "tags" => tags.nil? ? current["tags"] : tags}
      append("state.jsonl", [record])
      record
    end

    def save_body(id, body)
      base = body_path(id)
      FileUtils.mkdir_p(File.dirname(base))
      path = "#{base}.#{extension(body.kind)}"
      replace("#{base}.json", JSON.generate(serialize_details(body)))
      replace(path, body.content.to_s)
      BODY_KINDS.each { |kind| FileUtils.rm_f("#{base}.#{kind}") unless path.end_with?(".#{kind}") }
      path
    end

    def body(id)
      base = body_path(id)
      kind = BODY_KINDS.find { |candidate| File.file?("#{base}.#{candidate}") }
      return nil unless kind

      details = read_details("#{base}.json")
      Body.new(kind: kind.to_sym, content: utf8(File.binread("#{base}.#{kind}")), base_url: details["base_url"],
        attachments: Array(details["attachments"]), headers: details["headers"].to_h)
    end

    def compact!
      remembered = latest("entries.jsonl").values.select { |record| record["deleted"] }
      rewrite("entries.jsonl", entries.map { |entry| serialize_entry(entry) } + remembered)
      rewrite("state.jsonl", latest("state.jsonl").values)
      self
    end

    private

    # Writes the last record of each id, unless it is stored already.
    def append(name, records)
      @lock.synchronize do
        log = sync(name)
        changed = records.to_h { |record| [record["id"].to_s, record] }
          .reject { |id, record| log[:records][id] == normalize_record(record) }
        next if changed.empty?

        lines = changed.each_value.map { |record| JSON.generate(record) << "\n" }.join
        # A writer that stopped halfway leaves a line without an end.
        File.open(log_path(name), "ab") { |file| file.write("#{"\n" if log[:torn]}#{lines}") }
      end
    end

    def latest(name)
      @lock.synchronize { sync(name)[:records].dup }
    end

    def latest_record(name, id)
      @lock.synchronize { sync(name)[:records][id.to_s] }
    end

    # Reads only what was appended since the last call, by this store or another process.
    def sync(name)
      log = @logs[name]
      stat = File.stat(log_path(name))
      if log.nil? || log[:inode] != stat.ino || stat.size < log[:offset]
        log = @logs[name] = {inode: stat.ino, offset: 0, records: {}, torn: false}
      end
      return log if log[:offset] == stat.size

      tail = File.open(log_path(name), "rb") { |file| file.seek(log[:offset]); file.read }.to_s
      complete = tail.rindex("\n")&.succ || 0
      log[:torn] = complete < tail.bytesize
      log[:offset] += complete
      tail.byteslice(0, complete).each_line do |line|
        record = JSON.parse(line.force_encoding(Encoding::UTF_8))
        log[:records][record["id"].to_s] = normalize_record(record) if record.is_a?(Hash)
      rescue JSON::ParserError, EncodingError
        next
      end
      log
    rescue Errno::ENOENT
      @logs[name] = {inode: nil, offset: 0, records: {}, torn: false}
    end

    # Earlier versions stored a star as the state, which lost whether the entry was read.
    def normalize_record(record)
      record["state"] == "starred" ? record.merge("state" => "read", "starred" => true) : record
    end

    def log_path(name)
      File.join(@index_root, name)
    end

    def body_path(id)
      digest = Digest::SHA256.hexdigest(id.to_s)
      File.join(@body_root, digest[0, 2], digest[2, 2], digest)
    end

    def serialize_details(body)
      attachments = Array(body.attachments).map { |item| item.is_a?(String) || !item.respond_to?(:to_h) ? utf8(item) : item.to_h }
      {"base_url" => utf8(body.base_url), "attachments" => attachments, "headers" => body.headers.to_h}
    end

    def read_details(path)
      details = JSON.parse(File.read(path, encoding: Encoding::UTF_8))
      details.is_a?(Hash) ? details : {}
    rescue Errno::ENOENT, JSON::ParserError
      {}
    end

    def utf8(value)
      value&.to_s&.dup&.force_encoding(Encoding::UTF_8)&.scrub
    end

    def replace(path, content)
      return if File.file?(path) && File.binread(path) == content.b

      temporary = "#{path}.tmp-#{Process.pid}-#{rand(1_000_000)}"
      File.binwrite(temporary, content)
      File.rename(temporary, path)
    ensure
      File.delete(temporary) if temporary && File.file?(temporary)
    end

    def serialize_entry(entry)
      {"id" => entry.id.to_s, "source_id" => entry.source_id.to_s, "title" => utf8(entry.title),
        "author" => utf8(entry.author), "published_at" => encode_time(entry.published_at),
        "updated_at" => encode_time(entry.updated_at), "url" => utf8(entry.url), "summary" => utf8(entry.summary),
        "tags" => Array(entry.tags).map { |tag| utf8(tag) }, "state" => entry.state.to_s, "parent_id" => entry.parent_id, "starred" => entry.starred}
    end

    def deserialize_entry(record, state)
      state ||= {}
      # The records stay in memory, so callers get their own strings.
      record = record.transform_values(&:dup)
      Entry.new(id: record["id"], source_id: record["source_id"], title: record["title"],
        author: record["author"], published_at: decode_time(record["published_at"]),
        updated_at: decode_time(record["updated_at"]), url: record["url"], summary: record["summary"],
        tags: Array(state["tags"] || record["tags"]).map(&:dup), state: (state["state"] || record["state"] || "unread").to_sym,
        parent_id: record["parent_id"], starred: [state["starred"], record["starred"]].compact.first || false)
    end

    def encode_time(value)
      value&.iso8601
    end

    def decode_time(value)
      Time.iso8601(value) if value && !value.empty?
    rescue ArgumentError
      # Another writer may have used a different format, which is slower to read.
      begin
        Time.parse(value)
      rescue ArgumentError
        nil
      end
    end

    def extension(kind)
      BODY_KINDS.include?(kind.to_s) ? kind.to_s : "text"
    end

    def rewrite(name, records)
      @lock.synchronize do
        replace(log_path(name), records.map { |record| JSON.generate(record) << "\n" }.join)
        @logs.delete(name)
      end
    end
  end
end
