require "file_utils"

# Publishes a successful reconciliation and restores prior bytes on I/O failure.
module Porting::App::Publication
  extend self
  private LOCK = Mutex.new

  def publish(config_path : String, expected : String, files : Hash(String, String)) : Nil
    LOCK.synchronize do
      unless File.read(config_path) == expected
        raise Porting::CLI::CommandError.new("configuration_changed", "Configuration changed during reconciliation; retry", 1)
      end
      previous = {} of String => String?
      begin
        files.each do |path, content|
          content_before = File.file?(path) ? File.read(path) : nil
          write(path, content)
          previous[path] = content_before
        end
      rescue error
        previous.each do |path, content|
          content ? write(path, content) : File.delete(path) if content || File.exists?(path)
        end
        raise error
      end
    end
  end

  private def write(path : String, content : String) : Nil
    Dir.mkdir_p(File.dirname(path))
    temporary = File.tempname(".porting-write", ".tmp", dir: File.dirname(path))
    begin
      File.write(temporary, content)
      File.rename(temporary, path)
    ensure
      File.delete(temporary) if File.exists?(temporary)
    end
  end
end
