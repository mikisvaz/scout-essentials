require_relative '../test_helper'
require 'scout/cmd'
require 'timeout'

class TestStreamCompletion < Test::Unit::TestCase
  def test_waiter_status_and_diagnostic
    io = CMD.cmd("echo 'RuntimeError: missing' >&2; echo closing-session >&2; exit 23",
                 pipe: true, save_stderr: true)
    error = assert_raise(ConcurrentStreamProcessFailed) { io.join }
    assert_equal 23, io.exit_status
    assert_match(/exit 23/, error.message)
    assert_match(/RuntimeError: missing/, error.message)
    assert_same error, assert_raise(ConcurrentStreamProcessFailed) { io.join }
  end

  def test_abort_forwards_existing_failure_once
    io = CMD.cmd("exit 23", pipe: true)
    error = RuntimeError.new("producer")
    io.stream_exception = error
    seen = []
    2.times { ConcurrentStream.setup(io, abort_callback: proc { |e| seen << e }) }
    assert_same error, assert_raise(RuntimeError) { io.join }
    assert_equal [error, error], seen
    ConcurrentStream.setup(io)
    assert io.aborted?
    io.abort
    assert_equal 2, seen.size
  end

  def test_block_failure_survives_cleanup
    io = CMD.cmd('exit 23', pipe: true)
    io.threads.last.join
    error = RuntimeError.new("inside block")
    assert_same error, assert_raise(RuntimeError) {
      ConcurrentStream.process_stream(io) { raise error }
    }
    assert io.closed?
  end

  def test_borrowed_destination
    dest = StringIO.new
    assert_raise(ConcurrentStreamProcessFailed) {
      Open.consume_stream(CMD.cmd('exit 23', pipe: true), false, dest, false)
    }
    refute dest.closed?
    def dest.<<(data)
      raise IOError, "write failed"
    end
    error = assert_raise(IOError) { Open.consume_stream(StringIO.new("data"), false, dest, false) }
    assert_equal "write failed", error.message
    refute dest.closed?
  end

  def test_abort_releases_lock_even_when_close_fails
    lock = Lockfile.new(tmpdir['resource.lock']).lock
    io = ConcurrentStream.setup(StringIO.new, lock: lock)
    def io.close
      raise "close failed"
    end
    assert_raise(RuntimeError) { io.abort }
    refute lock.locked?
    refute File.exist?(lock.path)
  ensure
    lock.unlock if lock && lock.locked?
  end

  def test_saver_owns_lock_until_publication
    lock = Lockfile.new(tmpdir['persist.lock'])
    target = tmpdir['result']
    publication = []
    lock.define_singleton_method(:unlock) do
      publication << File.exist?(target)
      super()
    end
    Timeout.timeout(5) do
      copy = Persist.persist('example', :string, path: target, lockfile: lock) { StringIO.new('ok') }
      assert_equal 'ok', copy.read
      assert_equal [true], publication
      assert_equal 'ok', File.read(target)
      refute lock.locked?
      refute File.exist?(lock.path)
    end
  ensure
    lock.unlock if lock && lock.locked?
  end

  def test_saver_setup_failure_before_first_read
    lock = Lockfile.new(tmpdir['early.lock'])
    previous = Open.sensible_write_dir
    Open.sensible_write_dir = tmpdir['not-a-directory']
    File.write(Open.sensible_write_dir, 'block creation')
    Timeout.timeout(5) do
      copy = Persist.persist('early', :string, path: tmpdir['result'], lockfile: lock) { StringIO.new('payload') }
      assert_raise_kind_of(StandardError) { copy.read }
      assert !copy.stream_exception.is_a?(Timeout::Error)
      sleep 0.01 while lock.locked?
      refute File.exist?(lock.path)
      refute File.exist?(tmpdir['result'])
      Lockfile.new(lock.path, retries: 1).lock { assert File.exist?(lock.path) }
    end
  ensure
    Open.sensible_write_dir = previous
    lock.unlock if lock && lock.locked?
  end
end
