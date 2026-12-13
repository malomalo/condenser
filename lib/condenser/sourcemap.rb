# frozen_string_literal: true

require 'json'

# An export's source map, as an asset for the writers and Condenser::Server.
#
# It also has helpers for reading and rewriting a map's "mappings", which are
# base64 VLQ encoded.
class Condenser::Sourcemap

  BASE64 = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

  # Decodes a map's "mappings" into lines of [column, source, line, column]
  # segments, all 0-based, or [column] for a segment without a source.
  def self.decode_mappings(mappings)
    source = line = column = 0
    mappings.split(';', -1).map do |generated|
      generated_column = 0
      generated.split(',').map do |segment|
        values = vlq_decode(segment)
        generated_column += values[0]
        next [generated_column] if values.size < 4
        source += values[1]
        line += values[2]
        column += values[3]
        [generated_column, source, line, column]
      end
    end
  end

  # The map's JSON without the sources no mapping uses. Chained through an
  # input map, Lightning CSS keeps its own input (e.g. the CSS Sass output,
  # under the stylesheet's own name) as a source that nothing maps to.
  def self.without_unused_sources(json)
    map = JSON.parse(json)
    lines = map['mappings'].split(';', -1).map { |line| line.split(',').map { |segment| vlq_decode(segment) } }

    # Segments give each source index relative to the previous one
    source = 0
    used = lines.flatten(1).filter_map { |segment| source += segment[1] if segment.size >= 4 }.uniq.sort
    return json if used.size == map['sources'].size

    index = used.each_with_index.to_h
    old_source = new_source = 0
    lines.flatten(1).each do |segment|
      next if segment.size < 4
      old_source += segment[1]
      segment[1] = index[old_source] - new_source
      new_source = index[old_source]
    end

    map['mappings'] = lines.map { |line| line.map { |segment| vlq_encode(segment) }.join(',') }.join(';')
    %w(sources sourcesContent).each { |key| map[key] = used.map { |i| map[key][i] } if map[key] }
    JSON.generate(map)
  end

  # A segment's values, each relative to the previous segment's.
  def self.vlq_decode(segment)
    values = []
    value = shift = 0
    segment.each_char do |char|
      digit = BASE64.index(char)
      value += (digit & 31) << shift
      if digit & 32 == 0
        values << (value.odd? ? -(value >> 1) : value >> 1)
        value = shift = 0
      else
        shift += 5
      end
    end
    values
  end

  def self.vlq_encode(values)
    values.map do |value|
      value = value < 0 ? (-value << 1) | 1 : value << 1
      digits = String.new
      loop do
        digit = value & 31
        value >>= 5
        digits << BASE64[value > 0 ? digit | 32 : digit]
        break if value == 0
      end
      digits
    end.join
  end

  attr_reader :path, :filename, :source, :etag

  def initialize(path:, filename:, source:, etag:)
    @path = path
    @filename = filename
    @source = source
    @etag = etag
  end

  def content_type
    'application/json'
  end

  def content_types
    [content_type]
  end

  def to_s
    @source
  end

  def length
    @source.bytesize
  end
  alias size length

  # A map has no map of its own, so it gets no SourceMap header.
  def sourcemap
    nil
  end

end
