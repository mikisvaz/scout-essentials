require_relative 'persist/serialize'
require_relative 'persist/open'
require_relative 'persist/path'

module Persist
  class << self
    attr :cache_dir
    def cache_dir=(cache_dir)
      @cache_dir = Path === cache_dir ? cache_dir : Path.setup(cache_dir)
    end

    def cache_dir
      @cache_dir ||= Path.setup("var/cache/persistence")
    end

    attr_writer :lock_dir
    def lock_dir
      @lock_dir ||= Path.setup("tmp/persist_locks").find
    end
  end

  def self.persistence_path(name, options = {})
    options = IndiferentHash.add_defaults options, :dir => Persist.cache_dir
    other_options = IndiferentHash.pull_keys options, :other
    name = name.filename if name.respond_to?(:filename) && name.filename
    persist_options = {}
    TmpFile.tmp_for_file(name, options.merge(persist_options), other_options)
  end

  MEMORY_CACHE = {}
  CONNECTIONS = {}
  def self.persist(name, type = :serializer, options = {}, &block)
    persist_options = IndiferentHash.pull_keys options, :persist 
    return yield if FalseClass === persist_options[:persist]

    file = persist_options[:path] || options[:path] || persistence_path(name, options)
    data = persist_options[:data] || options[:data]
    check = persist_options[:check] || options[:check]
    no_load = persist_options[:no_load] || options[:no_load]

    update = options[:update] || persist_options[:update]
    update = Open.mtime(update) if Path === update

    update = true if file.outdated?(check) if Path === file && check
    if update
      file_mtime = Open.mtime(file)
      update = file_mtime >= update ? false : true if file_mtime && Time === update
      update = file_mtime >= (Time.now - update) ? false : true if file_mtime && Numeric === update
    end

    if type == :memory
      repo = options[:memory] || options[:repo] || MEMORY_CACHE
      if update
        repo[file] = yield
      else
        repo[file] = yield unless repo.include? file
      end
      return repo[file]
    end

    lockfile = persist_options[:lockfile] || options[:lockfile] || Persist.persistence_path(file + '.persist', {:dir => Persist.lock_dir}) if String === file

    Open.lock lockfile do |lock|
      if Open.exist?(file) && ! update
        if TrueClass === no_load
          file
        else
          Persist.load(file, type)
        end
      else
        begin
          Open.rm(file.find) if update && Open.exists?(file)

          file = file.find if Path === file
          if block.arity == 1
            if data
              yield(data)
              res = data
            else
              return yield(file)
            end
          else
            res = yield
          end

          if res.nil?
            if no_load
              Log.debug "Empty result and no_load is '#{no_load}'"
              return file
            else
              if type.nil?
                Log.debug "Empty result and no persist type; not loading result file"
                return nil
              else
                Log.debug "Empty result; loading #{type} result from file"
                return Persist.load(file, type)
              end
            end
          end

          if IO === res || StringIO === res
            tee_copies = options[:tee_copies] || 1
            main, *copies = Open.tee_stream_thread_multiple res, tee_copies + 1
            t = Thread.new do
              Thread.current.report_on_exception = false
              # The saver owns the transferred lock through publication.
              # Input EOF may precede the rename, or setup may fail before read.
              begin
                Thread.current["name"] = "file saver: " + file
                Open.sensible_write(file, main)
              rescue Exception => error
                begin
                  main.abort(error) unless main.aborted?
                ensure
                  raise error
                end
              ensure
                lock.unlock if lock && lock.locked?
              end
            end
            Thread.pass until t["name"]
            copies.each_with_index do |copy,i|
              next_stream = copies[i+1] if copies.length > i
              ConcurrentStream.setup copy, :threads => t, :filename => file, :autojoin => true, :next => next_stream
            end
            res = copies.first
            raise KeepLocked.new(res)
          else
            pres = Persist.save(res, file, type)
            res = pres unless pres.nil?
          end
        rescue Exception => e
          begin
            Thread.handle_interrupt(Exception => :never) do
              if Open.exist?(file)
                Log.debug "Failed persistence #{file} - erasing"
                Open.rm_rf file
              else
                Log.debug "Failed persistence #{file}"
              end
            end unless DontPersist === e
          rescue
          ensure
            raise e unless options[:canfail]
          end
        end
        
        if TrueClass === no_load
          file
        else
          res
        end
      end
    end
  end

  def self.memory(name, options = {}, &block)
    options[:persist_path] ||= options[:path] ||= [name, options[:key]].compact * ":" if options[:key]
    self.persist(name, :memory, options, &block)
  end

end
