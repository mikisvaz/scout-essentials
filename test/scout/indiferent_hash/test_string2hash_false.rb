require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/indiferent_hash'

class TestIndiferentString2HashFalse < Test::Unit::TestCase
  def test_true_becomes_trueclass
    assert_equal({ 'a' => true }, IndiferentHash.string2hash('a=true'))
  end

  def test_false_becomes_falseclass
    assert_equal({ 'a' => false }, IndiferentHash.string2hash('a=false'))
    assert_equal({ merge: false, one2one: true }, IndiferentHash.string2hash(':merge=false#:one2one=true'))
    assert_equal({ merge: false }, IndiferentHash.string2hash(IndiferentHash.hash2string(merge: false)))
    assert_equal({ 'a' => 'false' }, IndiferentHash.string2hash('a="false"'))
  end

  def test_parse_options_preserves_boolean_false
    assert_equal false, IndiferentHash.parse_options('merge=false')['merge']
    assert_equal true, IndiferentHash.parse_options('merge=true')['merge']
  end
end
