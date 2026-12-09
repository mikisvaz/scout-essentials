require File.expand_path(__FILE__).sub(%r(/test/.*), '/test/test_helper.rb')
require 'scout/misc/digest'
require 'digest/md5'
require 'tmpdir'
require 'socket'
require 'timeout'

class TestMiscDigestFreshness < Test::Unit::TestCase
  def with_source
    Dir.mktmpdir('scout-digest-freshness') do |dir|
      file = File.join(dir, 'source.tsv')
      File.binwrite(file, "original\n")
      yield file, file + '.md5'
    end
  end

  def write_sidecar(sidecar, value, time)
    File.binwrite(sidecar, value + "\n")
    File.utime(time, time, sidecar)
  end

  def test_fresh_sidecar_is_used_and_never_rewritten
    with_source do |file, sidecar|
      # Deliberately distinguish the precomputed value from recomputation.
      precomputed = 'f' * 32
      write_sidecar(sidecar, precomputed, File.ctime(file) + 60)
      before = File.binread(sidecar)
      assert_equal precomputed, Misc.digest_file(file)
      assert_equal before, File.binread(sidecar)
    end
  end

  def test_stale_sidecar_is_ignored_and_left_untouched
    with_source do |file, sidecar|
      old_digest = Digest::MD5.file(file).hexdigest
      write_sidecar(sidecar, old_digest, Time.now - 10)
      File.binwrite(file, "changed\n")
      assert_equal Digest::MD5.file(file).hexdigest, Misc.digest_file(file)
      assert_equal old_digest + "\n", File.binread(sidecar)
    end
  end

  def test_restoring_mtime_cannot_preserve_stale_sidecar_identity
    with_source do |file, sidecar|
      original_mtime = Time.at(1_600_000_000)
      File.utime(original_mtime, original_mtime, file)
      old_digest = Digest::MD5.file(file).hexdigest
      write_sidecar(sidecar, old_digest, Time.now - 10)
      File.binwrite(file, "changed\n")
      File.utime(original_mtime, original_mtime, file)
      assert_operator File.mtime(file), :<, File.mtime(sidecar)
      assert_operator File.ctime(file), :>, File.mtime(sidecar)
      assert_equal Digest::MD5.file(file).hexdigest, Misc.digest_file(file)
    end
  end

  def test_atomic_replacement_with_old_mtime_invalidates_sidecar
    with_source do |file, sidecar|
      write_sidecar(sidecar, Digest::MD5.file(file).hexdigest, Time.now - 10)
      replacement = file + '.new'
      File.binwrite(replacement, "replacement\n")
      old_mtime = Time.at(1_600_000_000)
      File.utime(old_mtime, old_mtime, replacement)
      File.rename(replacement, file)
      assert_operator File.mtime(file), :<, File.mtime(sidecar)
      assert_equal Digest::MD5.file(file).hexdigest, Misc.digest_file(file)
    end
  end

  def test_missing_source_cannot_be_identified_by_leftover_sidecar
    with_source do |file, sidecar|
      write_sidecar(sidecar, Digest::MD5.file(file).hexdigest, Time.now + 60)
      File.unlink(file)
      assert_raise(Errno::ENOENT) { Misc.digest_file(file) }
    end
  end

  def test_pathname_string_digest_is_not_memoized_across_a_write
    with_source do |file, _sidecar|
      # Fresh ordinary String instances exercise digest_str's String branch,
      # not an already annotated Path object.
      first = Misc.digest_str(String.new(file))
      assert_equal Path.setup(String.new(file)).digest_str, first
      File.binwrite(file, "different\n")
      second = Misc.digest_str(String.new(file))
      assert_equal Path.setup(String.new(file)).digest_str, second
      refute_equal first, second
    end
  end

  def test_socket_and_fifo_identities_ignore_sidecars
    with_source do |file, _sidecar|
      socket = file + '.sock'
      server = UNIXServer.new(socket)
      begin
        write_sidecar(socket + '.md5', 'f' * 32, Time.now + 60)
        assert_match(/\Anonregular-socket-/, Misc.digest_file(socket))
      ensure
        server.close
      end
      fifo = file + '.fifo'
      assert system('mkfifo', fifo), 'mkfifo is required for this Unix regression'
      write_sidecar(fifo + '.md5', 'f' * 32, Time.now + 60)
      Timeout.timeout(2) do
        assert_match(/\Anonregular-fifo-/, Misc.digest_file(fifo))
      end
    end
  end

  def test_nonregular_sidecar_is_not_opened
    with_source do |file, sidecar|
      assert system('mkfifo', sidecar)
      Timeout.timeout(2) do
        assert_equal Digest::MD5.file(file).hexdigest, Misc.digest_file(file)
      end
    end
  end

  def test_existing_large_file_digest_policy_is_unchanged
    with_source do |file, _sidecar|
      File.truncate(file, 10_000_001)
      assert_equal Misc.fast_file_md5(file), Misc.digest_file(file)
    end
  end
end
