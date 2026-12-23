# frozen_string_literal: true

require "cgi/escape"

module Dubhe
  # The part of Markdown that notes use: headings, paragraphs, lists, quotes, rules, fenced
  # code, emphasis, links, and images. Raw HTML stays visible as text.
  module Markdown
    MAX_DEPTH = 16
    FENCE = /\A {0,3}(`{3,}|~{3,})/
    HEADING = /\A {0,3}(\#{1,6})(?:[ \t]+(.*))?\z/
    RULE = /\A {0,3}([-*_])(?:[ \t]*\1){2,}[ \t]*\z/
    QUOTE = /\A {0,3}> ?/
    ITEM = /\A( *)([-*+]|\d{1,9}[.)])( +)(?=\S)/
    TARGET = /\(\s*([^\s()]*(?:\([^\s()]*\)[^\s()]*)*)(?:\s+[^()]*)?\)/

    module_function

    def to_html(text)
      lines = text.to_s.delete("\0").lines.map { |line| line.chomp.sub(/\A[ \t]+/) { |indent| indent.gsub("\t", "    ") } }
      blocks(lines, 0)
    end

    def blocks(lines, depth)
      output = []
      paragraph = []
      index = 0
      while index < lines.length
        line = lines[index]
        nested = depth < MAX_DEPTH
        block = if (match = line.match(FENCE)) then code(lines, index, match[1])
                elsif (match = line.match(HEADING)) then [heading(match), index + 1]
                elsif line.match?(RULE) then ["<hr>", index + 1]
                elsif nested && line.match?(QUOTE) then quote(lines, index, depth)
                elsif nested && line.match?(ITEM) then list(lines, index, depth)
                elsif line.strip.empty? then [nil, index + 1]
                end
        if block
          output << "<p>#{inline(paragraph.join(" "))}</p>" if paragraph.any?
          paragraph = []
          output << block[0]
          index = block[1]
        else
          paragraph << line.strip
          index += 1
        end
      end
      output << "<p>#{inline(paragraph.join(" "))}</p>" if paragraph.any?
      output.join
    end

    def code(lines, index, fence)
      finish = (index + 1...lines.length).find { |line| lines[line].strip.match?(/\A#{Regexp.escape(fence)}#{Regexp.escape(fence[0])}*\z/) } || lines.length
      content = lines[index + 1...finish].map { |line| "#{line}\n" }.join
      ["<pre><code>#{CGI.escapeHTML(content)}</code></pre>", finish + 1]
    end

    def heading(match)
      level = match[1].length
      "<h#{level}>#{inline(match[2].to_s.strip.sub(/(?:\A|[ \t])#+\z/, "").strip)}</h#{level}>"
    end

    def quote(lines, index, depth)
      finish = (index...lines.length).find { |line| !lines[line].match?(QUOTE) } || lines.length
      ["<blockquote>#{blocks(lines[index...finish].map { |line| line.sub(QUOTE, "") }, depth + 1)}</blockquote>", finish]
    end

    def list(lines, index, depth)
      first = lines[index].match(ITEM)
      ordered = first[2].match?(/\d/)
      items = []
      offset = 0
      while index < lines.length
        line = lines[index]
        match = line.match(ITEM)
        indent = line[/\A */].length
        if match && (items.empty? || indent < offset)
          break if match[2].match?(/\d/) != ordered || line.match?(RULE)

          offset = match[0].length
          items << [line[offset..]]
        elsif line.strip.empty?
          following = lines[index + 1]
          break unless following && (following.match?(ITEM) || (following.start_with?(" " * offset) && !following.strip.empty?))

          items.last << ""
        elsif indent >= offset
          items.last << line[offset..]
        elsif items.last.last.empty? || [FENCE, HEADING, RULE, QUOTE].any? { |starter| line.match?(starter) }
          break
        else
          items.last << line.strip
        end
        index += 1
      end
      name = ordered ? "ol" : "ul"
      start = first[2].to_i
      attribute = ordered && start != 1 ? " start=\"#{start}\"" : ""
      ["<#{name}#{attribute}>#{items.map { |item| "<li>#{item_html(item, depth)}</li>" }.join}</#{name}>", index]
    end

    def item_html(lines, depth)
      lines = lines[0...-1] while lines.last == ""
      html = blocks(lines, depth + 1)
      lines.include?("") ? html : html.sub(%r{\A<p>(.*?)</p>}m, '\1')
    end

    # Finished tags wait in a table, so later rules cannot match inside an address or code.
    def inline(text)
      finished = []
      keep = ->(html) { "\0#{(finished << html).length - 1}\0" }
      wrap = ->(name, content) { "#{keep.call("<#{name}>")}#{content}#{keep.call("</#{name}>")}" }

      text = CGI.escapeHTML(text)
      text = text.gsub(/``([^`]+(?:`[^`]+)*)``|`([^`]+)`|\\([[:punct:]])/) do
        match = Regexp.last_match
        match[3] ? keep.call(match[3]) : keep.call("<code>#{(match[1] || match[2]).strip}</code>")
      end
      text = text.gsub(/!\[([^\[\]]*)\]#{TARGET}/) { keep.call("<img src=\"#{Regexp.last_match(2)}\" alt=\"#{Regexp.last_match(1)}\">") }
      text = text.gsub(/\[([^\[\]]*)\]#{TARGET}/) do
        match = Regexp.last_match
        "#{keep.call("<a href=\"#{match[2]}\">")}#{match[1]}#{keep.call("</a>")}"
      end
      text = text.gsub(/&lt;(https?:(?:(?!&[lg]t;)\S)+)&gt;/) { keep.call("<a href=\"#{Regexp.last_match(1)}\">#{Regexp.last_match(1)}</a>") }
      [["em", "*"], ["strong", "**"], ["em", "*"], ["strong", "__"], ["em", "_"], ["del", "~~"]].each do |name, mark|
        text = text.gsub(EMPHASIS.fetch(mark)) { wrap.call(name, Regexp.last_match(1)) }
      end
      restore(text, finished)
    end

    EMPHASIS = {
      "*" => /(?<!\*)\*([^\s*](?:[^*]*[^\s*])?)\*(?!\*)/,
      "**" => /\*\*([^\s*](?:[^*]*[^\s*])?)\*\*/,
      "_" => /(?<![[:alnum:]_])_([^\s_](?:[^_]*[^\s_])?)_(?![[:alnum:]_])/,
      "__" => /(?<![[:alnum:]_])__([^\s_](?:[^_]*[^\s_])?)__(?![[:alnum:]_])/,
      "~~" => /~~([^\s~](?:[^~]*[^\s~])?)~~/
    }.freeze
    private_constant :EMPHASIS

    def restore(text, finished)
      text.gsub(/\0(\d+)\0/) { restore(finished[Regexp.last_match(1).to_i], finished) }
    end
  end
end
