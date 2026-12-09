module Misc
  MAX_ARRAY_DIGEST_LENGTH = 100_000

  def self.digest_str(obj)
    if obj.respond_to?(:digest_str)
      obj.digest_str
    else
      case obj
      when String
          if Path.is_filename?(obj) && Open.exists?(obj)
            # A pathname does not identify immutable contents. Re-evaluate the
            # Path digest so writes/replacements in this process are visible.
            Path.setup(obj).digest_str
          else
            obj.dup
          end
      when Integer, Symbol
        obj.to_s
      when Array
        if obj.length > MAX_ARRAY_DIGEST_LENGTH
          length = obj.length
          mid = length/2
          sample_pos = [1, 2, mid, length-2, length-1]
          "[#{length}:" + obj.values_at(*sample_pos).inject(""){|acc,o| acc.empty? ? Misc.digest_str(o) : acc << ', ' << Misc.digest_str(o) } << ']'
        else
          '[' + obj.inject("".dup){|acc,o| acc.empty? ? Misc.digest_str(o) : acc << ', ' << Misc.digest_str(o) } << ']'
        end
      when Hash
        '{' + obj.inject(""){|acc,p| s = Misc.digest_str(p.first) + "=" << Misc.digest_str(p.last); acc.empty? ? s : acc << ', ' << s } << '}'
      when Integer
        obj.to_s
      when Float
        if obj % 1 == 0
          obj.to_i.to_s
        elsif obj.abs > 10
          "%.1f" % obj
        elsif obj.abs > 1
          "%.3f" % obj
        else
          "%.6f" % obj
        end
      when TrueClass
        "true"
      when FalseClass
        "false"
      when Proc
        Misc.digest obj.source_location
      else
        obj.inspect
      end
    end
  end

  def self.digest(obj)
    str = String === obj ? obj : Misc.digest_str(obj)
    Digest::MD5.hexdigest(str)
  end

  def self.file_md5(file)
    file = file.find if Path === file
    file = File.expand_path(file)
    begin
      Digest::MD5.file(file).hexdigest
    rescue
      Digest::MD5.hexdigest(file)
    end
  end

  def self.fast_file_md5(file, sample = 3_000_000)
    size = File.size(file)
    sample_txt = size.to_s << ":" 
    begin
      File.open(file) do |f|
        sample_txt << f.read(sample)
        f.seek(size/2)
        sample_txt << f.read(sample)
        f.seek(size - sample - 1)
        sample_txt << f.read(sample)
      end
    rescue
      Log.exception $!
      sample_txt = "Error sampling file: #{$!.message}"
    end
    Digest::MD5.hexdigest(sample_txt)
  end

  def self.digest_file(file)
    file = file.find if Path === file
    file = File.expand_path(file)

    stat = File.stat(file)
    ftype = stat.ftype
    if %w[fifo socket].include?(ftype)
      return "nonregular-#{ftype}-#{stat.dev}:#{stat.ino}:#{stat.mode}"
    end

    # Sidecars are optional precomputed digests, not authoritative identities
    # for files changed since they were written. ctime also catches replacement
    # or a write followed by restoration of the original mtime.
    md5_file = file + '.md5'
    if stat.file?
      begin
        md5_stat = File.stat(md5_file)
        if md5_stat.file? && md5_stat.mtime >= [stat.mtime, stat.ctime].max
          return Open.read(md5_file).strip
        end
      rescue Errno::ENOENT, Errno::ENOTDIR
        # The optional sidecar does not exist (or disappeared).
      end
    end

    # Retain the existing large-file sampling policy and digest identities.
    # This is approximate: it does not detect changes outside sampled regions.
    if stat.size > 10_000_000
      fast_file_md5(file)
    else
      file_md5(file)
    end
  end
end
