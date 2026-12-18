require_relative 'indiferent_hash'

module AbortedStream
  attr_accessor :exception
  def self.setup(obj, exception = nil)
    obj.extend AbortedStream
    obj.exception = exception
  end
end

module ConcurrentStream
  attr_accessor :threads, :pids, :callback, :abort_callback, :filename, :joined, :aborted, :autojoin, :lock, :no_fail, :pair, :thread, :stream_exception, :log, :std_err, :next, :exit_status

  def self.setup(stream, options = {}, &block)
    threads, pids, callback, abort_callback, filename, autojoin, lock, no_fail, pair, next_stream = IndiferentHash.process_options options,
      :threads, :pids, :callback, :abort_callback, :filename, :autojoin, :lock, :no_fail, :pair, :next

    stream.extend ConcurrentStream unless ConcurrentStream === stream

    stream.threads ||= []
    stream.pids ||= []
    stream.threads.concat(Array === threads ? threads : [threads]) unless threads.nil?
    stream.pids.concat(Array === pids ? pids : [pids]) unless pids.nil? or pids.empty?
    stream.autojoin = autojoin unless autojoin.nil?
    stream.no_fail = no_fail unless no_fail.nil?
    stream.std_err ||= ""

    stream.next = next_stream unless next_stream.nil?
    stream.pair = pair unless pair.nil?

    callback = block if block_given?
    if callback
      if stream.callback
        old_callback = stream.callback
        stream.callback = Proc.new do
          old_callback.call
          callback.call
        end
      else
        stream.callback = callback
      end
    end

    if abort_callback
      if stream.abort_callback
        old_abort_callback = stream.abort_callback
        stream.abort_callback = Proc.new do |error|
          begin
            old_abort_callback.arity == 0 ? old_abort_callback.call : old_abort_callback.call(error)
          ensure
            abort_callback.arity == 0 ? abort_callback.call : abort_callback.call(error)
          end
        end
      else
        stream.abort_callback = abort_callback
      end
    end

    stream.filename = filename if filename

    stream.lock = lock unless lock.nil?

    stream.aborted = false if stream.aborted.nil?

    stream
  end

  def filename 
    @filename || self.inspect.split(":").last[0..-2]
  end

  def annotate(stream)
    ConcurrentStream.setup(stream, :threads => threads, :pids => pids, :callback => callback, :abort_callback => abort_callback, :filename => filename, :autojoin => autojoin, :lock => lock)
    stream
  end

  def clear
    @threads = @pids = @callback = @abort_callback = @joined = nil
  end

  def joined?
    @joined
  end

  def aborted?
    @aborted
  end

  def join_threads
    if @threads
      @threads.each do |t|
        next if t == Thread.current
        begin
          t.join
          status = t.value
          if Process::Status === status
            # Open3's waiter already reaped this child.
            pid = status.pid
            @pids.delete(pid) if @pids
            self.exit_status = status.exitstatus
            unless status.success? || no_fail
              detail = status.signaled? ? "signal #{status.termsig}" : "exit #{status.exitstatus}"
              line = nil
              std_err.to_s.each_line { |l| line = l if l.b.match?(/error|exception/i) }
              line ||= log
              msg = "Command #{detail}"
              msg << ". #{line.strip}" unless line.to_s.strip.empty?
              raise ConcurrentStreamProcessFailed.new(pid, msg, self)
            end
          end
        rescue Exception
          if no_fail
            Log.low "Not failing on exception joining thread in ConcurrenStream - #{filename} - #{$!.message}"
          else
            Log.low "Exception joining thread in ConcurrenStream #{Log.fingerprint self} - #{Log.fingerprint t} - #{$!.message}"
            stream_raise_exception $!
          end
        end
      end
    end
    @threads = []
  end

  def join_pids
    if @pids and @pids.any?
      @pids.each do |pid|
        begin
          Process.waitpid(pid, Process::WUNTRACED)
          self.exit_status = $?.exitstatus
          stream_raise_exception ConcurrentStreamProcessFailed.new(pid, "Error in waitpid", self) unless $?.success? or no_fail
        rescue Errno::ECHILD
        end
      end
      @pids = []
    end
  end

  def join_callback
    if @callback and not joined?
      begin
        @callback.call
      ensure
        @callback = nil
      end
    end
  end

  def join
    begin
      join_threads
      join_pids
      raise stream_exception if stream_exception
      join_callback
      close unless closed?
    ensure
      @joined = true
      begin
        lock.unlock if lock && lock.locked?
      rescue
        Log.exception $!
      end
      raise stream_exception if stream_exception
    end
  end

  def abort_threads(exception = nil)
    return unless @threads and @threads.any?
    name = Log.fingerprint(Thread.current)
    name += " - file:#{filename}" if filename
    Log.low "Aborting threads (#{name}) - #{@threads.collect{|t| Log.fingerprint(t) } * ", "}"

    threads = @threads.dup
    @threads.clear
    aborted_threads = []
    threads.each do |t|
      next if t == Thread.current
      next if t["aborted"]
      t["aborted"] = true
      exception ||= Aborted.new
      Log.debug "Aborting thread #{Log.fingerprint(t)} with exception: #{exception}"
      begin
        t.raise(exception)
        aborted_threads << t
      rescue ThreadError => error
        Log.low "Error signalling stream helper: #{error.message}"
      end
    end

    aborted_threads.each do |t|
      begin
        t.join
      rescue Exception => error
        # Thread#join re-raises the cancellation sent above.
        raise unless error.equal?(exception) || StandardError === error
        Log.low "Error stopping stream helper: #{error.message}" unless error.equal?(exception)
      end
    end
  end

  def abort_pids
    @pids.each do |pid|
      begin
        Log.low "Killing PID #{pid} in ConcurrentStream #{filename}"
        Process.kill :INT, pid
      rescue Errno::ESRCH
      end
    end if @pids
    @pids = []
  end

  def abort(exception = nil)
    self.stream_exception ||= exception
    exception = stream_exception
    if @aborted
      Log.medium "Already aborted stream #{Log.fingerprint self} [#{@aborted}]"
      return
    else
      Log.medium "Aborting stream #{Log.fingerprint self} [#{@aborted}]"
    end
    AbortedStream.setup(self, exception)
    @aborted = true
    begin
      begin
        @abort_callback.call exception if @abort_callback
      ensure
        @callback = @abort_callback = nil
        begin
          abort_threads(exception)
        ensure
          begin
            abort_pids
          ensure
            @pair.abort(exception) if @pair && @pair.respond_to?(:abort) && !@pair.aborted?
          end
        end
      end
    ensure
      begin
        close unless closed?
      ensure
        lock.unlock if lock && lock.locked?
      end
    end
  end

  def close(*args)
    if autojoin
      begin
        super(*args)
      rescue Exception
        self.abort
        self.join
        stream_raise_exception $!
      ensure
        self.join if ! @stream_exception && (self.closed? || self.eof?)
      end
    else
      begin
        super(*args)
      rescue IOError
      end unless self.closed?
    end
  end

  def read(*args)
    begin
      super(*args)
    rescue Exception
      @stream_exception ||= $!
      self.abort
      raise @stream_exception
    ensure
      if ! @stream_exception && autojoin && ! closed?
        begin
          done = eof?
        rescue Exception
          self.abort($!)
          raise $!
        end
        close if done
      end
      join if autojoin && (closed? || @stream_exception)
    end
  end

  def add_callback(&block)
    old_callback = callback
    @callback = Proc.new do
      old_callback.call if old_callback
      block.call
    end
  end

  def stream_raise_exception(exception)
    # abort propagates to helpers, skipping the current thread.
    abort(exception)
  end

  def self.process_stream(stream, close: true, join: true, message: "process_stream", **kwargs, &block)
    ConcurrentStream.setup(stream, **kwargs)
    begin
      begin
        yield
      rescue Exception => primary
        # A failed block must cancel its producer before waiting for it.
        begin
          stream.abort(primary) unless stream.aborted?
        ensure
          raise primary
        end
      ensure
        unless stream.aborted?
          stream.close if close && stream.respond_to?(:close) && ! (stream.respond_to?(:closed?) && stream.closed?)
          stream.join if join && stream.respond_to?(:join) && ! stream.joined?
        end
      end
    rescue Aborted
      Log.low "Aborted #{message}: #{$!.message}"
      stream.abort($!) if stream.respond_to?(:abort) && ! stream.aborted?
      raise $!
    rescue Exception
      Log.low "Exception #{message}: #{$!.message}"
      stream.abort($!) if stream.respond_to?(:abort) && ! stream.aborted?
      raise $!
    end
  end
end
