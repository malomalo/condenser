require 'test_helper'

class SourcemapMappingsTest < ActiveSupport::TestCase

  test 'vlq_encode and vlq_decode' do
    { [0, 0, 0, 0] => 'AAAA', [1] => 'C', [-1] => 'D', [15] => 'e', [16] => 'gB', [-16] => 'hB', [20, 0, 1, 0] => 'oBACA' }.each do |values, segment|
      assert_equal segment, Condenser::Sourcemap.vlq_encode(values)
      assert_equal values, Condenser::Sourcemap.vlq_decode(segment)
    end
  end

  test 'vlq_decode reverses vlq_encode' do
    random = Random.new(1)
    500.times do
      values = Array.new(random.rand(1..5)) { random.rand(-(1 << 30)..(1 << 30)) }
      assert_equal values, Condenser::Sourcemap.vlq_decode(Condenser::Sourcemap.vlq_encode(values))
    end
  end

  test 'decode_mappings gives absolute positions' do
    # Columns restart on each line, the source, line and column carry over
    assert_equal [
      [[0, 0, 0, 0], [2, 0, 0, 2]],
      [],
      [[0, 1, 1, 2], [3]]
    ], Condenser::Sourcemap.decode_mappings('AAAA,EAAE;;ACCA,G')
  end

  test 'without_unused_sources drops a source nothing maps to' do
    json = JSON.generate(version: 3, sources: ['app.css', 'app.scss'], sourcesContent: ['.a{}', '.a { }'], names: [], mappings: 'ACCA,oBACA')
    map = JSON.parse(Condenser::Sourcemap.without_unused_sources(json))

    assert_equal ['app.scss'], map['sources']
    assert_equal ['.a { }'], map['sourcesContent']
    assert_equal 'AACA,oBACA', map['mappings']
    assert_equal [[[0, 0, 1, 0], [20, 0, 2, 0]]], Condenser::Sourcemap.decode_mappings(map['mappings'])
  end

  test 'without_unused_sources renumbers the sources after one it drops' do
    json = JSON.generate(version: 3, sources: %w(a.scss b.scss c.scss), names: [], mappings: 'AAAA,CEAA')
    map = JSON.parse(Condenser::Sourcemap.without_unused_sources(json))

    assert_equal %w(a.scss c.scss), map['sources']
    assert_nil map['sourcesContent']
    assert_equal [[[0, 0, 0, 0], [1, 1, 0, 0]]], Condenser::Sourcemap.decode_mappings(map['mappings'])
  end

  test 'without_unused_sources returns a map whose sources are all used as it is' do
    json = JSON.generate(version: 3, sources: %w(a.scss b.scss), names: [], mappings: 'AAAA,CCAA')
    assert_same json, Condenser::Sourcemap.without_unused_sources(json)
  end

end
