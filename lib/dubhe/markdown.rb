# frozen_string_literal: true

require "beid"
require "cgi/escape"

module Dubhe
  # Turns the Markdown that Beid reads into HTML. Raw HTML passes through, so the result
  # needs a Policy like any other document.
  module Markdown
    TAGS = {paragraph: "p", block_quote: "blockquote", list: "ul", emphasis: "em", strong: "strong",
            strikethrough: "del", table: "table"}.freeze
    HIDDEN = %i[link_definition table_separator front_matter].freeze
    private_constant :TAGS, :HIDDEN

    module_function

    def to_html(text) = children(Beid::Document.parse(text.to_s.delete("\0")).root)

    # The title in the front matter, or else the text of the first main heading.
    def title(text)
      document = Beid::Document.parse(text)
      named = document.front_matter.to_s[/^title:[ \t]*(\S.*)$/, 1]
      return named.strip.sub(/\A(["'])(.*)\1\z/, '\2') if named

      heading = document.each_node(:heading).find { |node| node.attributes[:level] == 1 }
      heading && Jabbah.parse(children(heading)).text
    end

    def render(node, tight: false)
      values = node.attributes
      case node.type
      when *TAGS.keys then tag(TAGS[node.type], node)
      when *HIDDEN then ""
      when :text then escape(node.text)
      when :softbreak then " "
      when :linebreak then "<br>"
      when :heading then tag("h#{values[:level]}", node)
      when :ordered_list then tag("ol", node, start: (values[:start] unless values[:start] == 1))
      when :list_item then "<li>#{children(node, tight: tight).sub(/\A([☑☐] )<p>/, '<p>\1')}</li>"
      when :task_checkbox then values[:checked] ? "☑ " : "☐ "
      when :thematic_break then "<hr>"
      when :code_span then "<code>#{escape(node.text)}</code>"
      when :code_block then "<pre><code>#{escape(node.text)}</code></pre>"
      when :link then tag("a", node, href: values[:destination], title: values[:title])
      when :image then "<img#{attributes(src: values[:destination], alt: plain(values[:label]), title: values[:title])}>"
      when :table_row then "<tr>#{node.children.map { |cell| tag(values[:kind] == :header ? "th" : "td", cell) }.join}</tr>"
      when :footnote_reference then "[#{escape(values[:identifier])}]"
      when :footnote_definition then "<div>[#{escape(values[:identifier])}] #{children(node)}</div>"
      when :html_block, :html_inline then node.text
      else children(node)
      end
    end

    # The paragraphs of a tight list have no tags of their own.
    def children(node, tight: false)
      node.children.map do |child|
        next children(child) if tight && child.type == :paragraph

        render(child, tight: node.attributes[:tight])
      end.join
    end

    def plain(label)
      CGI.unescapeHTML(to_html(label).gsub(/<img[^>]* alt="([^"]*)"[^>]*>/, '\1').gsub(/<[^>]*>/, ""))
    end

    def tag(name, node, **values) = "<#{name}#{attributes(**values)}>#{children(node)}</#{name}>"

    def attributes(**values) = values.compact.map { |name, value| " #{name}=\"#{escape(value)}\"" }.join

    def escape(text) = CGI.escapeHTML(text.to_s)
  end
end
