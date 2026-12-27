# frozen_string_literal: true

module Dubhe
  module Render
    # EXTRACTION CANDIDATE: document renderer
    # Canopus and hadar can share this once a second consumer needs it.
    HANDLERS = {
      "p" => :paragraph, "h1" => :heading, "h2" => :heading, "h3" => :heading,
      "h4" => :heading, "h5" => :heading, "h6" => :heading, "li" => :list_item,
      "blockquote" => :quote, "pre" => :code_block, "hr" => :rule,
      "br" => :break, "table" => :table, "figure" => :figure
    }.freeze
    BLOCKS = (HANDLERS.keys + %w[html body div section article main header footer ul ol dl dt dd figcaption]).freeze
    # Characters that take two columns of a terminal.
    WIDE = /[\u1100-\u115F\u2E80-\u303E\u3041-\uA4CF\uAC00-\uD7A3\uF900-\uFAFF\uFE30-\uFE6F\uFF00-\uFF60\uFFE0-\uFFE6\u{1F300}-\u{1FAFF}\u{20000}-\u{3FFFD}]/
    IGNORED = %w[head title script style iframe object embed form].freeze

    module_function

    # With links: true, the address follows the text of each link.
    def call(node, theme: {}, links: false)
      roots = node.respond_to?(:root) ? node.children : [node]
      roots.map { |root| render_node(root, theme, links: links) }.join.gsub(/[ \t]+$/, "").gsub(/\n{3,}/, "\n\n").strip
    end

    def render_node(node, theme, links: false, marker: "•")
      return node.data.to_s.gsub(/[ \t\r\n\f]+/, " ") if node.text?
      return "" unless node.element?
      return "" if IGNORED.include?(node.name)
      return node["alt"].to_s.strip.then { |alt| alt.empty? ? "" : "[#{alt}]" } if node.name == "img"

      content = render_children(node, theme, links)
      case HANDLERS[node.name]
      when :heading then "\n#{content.strip}\n"
      when :paragraph then "\n#{content.strip}\n"
      when :list_item then "\n#{marker} #{content.strip.gsub("\n", "\n  ")}"
      when :quote then "\n#{content.strip.lines.map { |line| "> #{line}" }.join}\n"
      when :code_block then "\n```\n#{node.text.delete_suffix("\n")}\n```\n"
      when :rule then "\n────────\n"
      when :break then "\n"
      when :table then "\n#{render_table(node)}\n"
      when :figure then "\n#{content.strip}\n"
      else
        return "\n#{content}\n" if BLOCKS.include?(node.name)

        links && node.name == "a" ? render_link(node, content) : content
      end
    end

    # Whitespace beside a block is markup layout, not text.
    def render_children(node, theme, links)
      children = node.children
      number = node["start"].to_s[/\A\s*-?\d+/]&.to_i || 1 if node.name == "ol"
      children.each_with_index.map do |child, index|
        if child.text? && child.data.to_s.strip.empty?
          beside = [index.zero? ? nil : children[index - 1], children[index + 1]]
          next "" if beside.any? { |sibling| sibling.nil? || block?(sibling) } && BLOCKS.include?(node.name)
        end
        if number && child.name == "li"
          number = child["value"].to_s[/\A\s*-?\d+/]&.to_i || number
          text = render_node(child, theme, links: links, marker: "#{number}.")
          number += 1
        else
          text = render_node(child, theme, links: links)
        end
        child.text? && index.positive? && block?(children[index - 1]) ? text.lstrip : text
      end.join
    end

    def block?(node)
      node.element? && BLOCKS.include?(node.name)
    end

    def render_link(node, content)
      href = node["href"].to_s
      href.empty? || href.start_with?("#") || content.strip == href ? content : "#{content} <#{href}>"
    end

    def render_table(node)
      rows = node.search("tr").map do |row|
        row.children.select { |child| child.element? && %w[td th].include?(child.name) }.map { |cell| cell.text.split.join(" ") }
      end
      return "" if rows.empty?

      width_count = rows.map(&:length).max.to_i
      widths = (0...width_count).map { |index| rows.filter_map { |row| row[index] && width(row[index]) }.max.to_i }
      rows.map do |row|
        values = (0...width_count).map { |index| row[index].to_s + " " * (widths[index] - width(row[index].to_s)) }
        "| #{values.join(" | ")} |"
      end.join("\n")
    end

    def width(text) = text.length + text.scan(WIDE).length
  end
end
