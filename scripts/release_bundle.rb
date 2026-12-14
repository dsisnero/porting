# frozen_string_literal: true

# Make a built release bundle self-contained.
#
# Crystal links the C runtime, OpenSSL, libyaml, libpcre2, libgc, SQLite and the
# tree-sitter runtime dynamically. On the build runner those resolve to
# Homebrew, MSYS2 or CI-only paths, so an archive built there fails on a clean
# machine. Copy the non-system libraries into the bundle, rewrite how they are
# found, and fail when a dependency is neither bundled nor a system library.
#
#   macOS:   dist/lib/*.dylib with @loader_path install names, ad-hoc signed
#   Linux:   dist/lib/*.so* with an $ORIGIN rpath (needs patchelf)
#   Windows: the needed DLLs next to porting.exe, where Windows finds them

require "fileutils"
require "open3"
require "pathname"

module ReleaseBundle
  # Libraries every supported OS provides; anything else must be bundled.
  SYSTEM_LIBRARIES = [
    /\Alib(c|m|dl|pthread|rt|resolv|util|nsl)\.so(\.\d+)*\z/,
    /\Ald-linux[-\w.]*\z/,
    /\Alibgcc_s\.so(\.\d+)*\z/,
    /\Alibiconv\.so(\.\d+)*\z/,
    /\AlibSystem\.B\.dylib\z/,
    /\Alibiconv\.\d+\.dylib\z/,
    /\Alibobjc\.A\.dylib\z/
  ].freeze

  SYSTEM_WINDOWS_DLLS = [
    /\A(ntdll|kernel32|kernelbase|user32|advapi32|shell32|ole32|oleaut32|gdi32|psapi|bcrypt|crypt32|iphlpapi|dnsapi|secur32|winmm|wldap32|normaliz|version|dbghelp|ws2_32|ucrtbase|vcruntime\d+|msvcp\d+|msvcr\d+|vcomp\d+)\.dll\z/i,
    /\Aapi-ms-win-[\w-]+\.dll\z/i,
    /\Aext-ms-[\w-]+\.dll\z/i
  ].freeze

  module_function

  def run(dist, platform)
    dist = Pathname.new(dist.to_s)
    case platform
    when /\Adarwin-/ then bundle_macos(dist)
    when /\Alinux-/ then bundle_linux(dist)
    when /\Awindows-/ then bundle_windows(dist)
    else raise "Unsupported platform for bundling: #{platform}"
    end
  end

  def system_library?(name)
    SYSTEM_LIBRARIES.any? { |pattern| pattern.match?(File.basename(name)) }
  end

  def system_dependency?(dependency)
    dependency.start_with?("/usr/lib/", "/System/") || system_library?(dependency)
  end

  def system_dll?(name)
    SYSTEM_WINDOWS_DLLS.any? { |pattern| pattern.match?(name) }
  end

  # --- macOS ---------------------------------------------------------------

  def macho_dependencies(path)
    out, err, status = Open3.capture3("otool", "-L", path.to_s)
    raise "otool -L #{path} failed: #{err}" unless status.success?
    out.lines.drop(1).map { |line| line.strip.split(" ").first }.compact.reject(&:empty?)
  end

  def bundle_macos(dist)
    binary = dist.join("porting")
    raise "Missing #{binary}" unless binary.file?
    libs = dist.join("lib")
    bundled = {}
    queue = macho_dependencies(binary).reject do |dependency|
      dependency.start_with?("@loader_path") || system_dependency?(dependency)
    end
    until queue.empty?
      dependency = queue.shift
      name = File.basename(dependency)
      next if bundled.key?(name)
      raise "Missing dependency #{dependency}" unless File.file?(dependency)
      bundled[name] = dependency
      queue.concat(
        macho_dependencies(dependency).reject do |nested|
          nested.start_with?("@loader_path") || system_dependency?(nested) || bundled.key?(File.basename(nested))
        end
      )
    end

    unless bundled.empty?
      FileUtils.mkdir_p(libs.to_s)
      bundled.each { |name, source| FileUtils.cp(File.realpath(source), libs.join(name).to_s) }
      bundled.each do |name, source|
        install_name_tool("-change", source, "@loader_path/lib/#{name}", binary)
      end
      bundled.each_key do |name|
        library = libs.join(name)
        install_name_tool("-id", "@loader_path/#{name}", library)
        macho_dependencies(library).each do |dependency|
          base = File.basename(dependency)
          install_name_tool("-change", dependency, "@loader_path/#{base}", library) if bundled.key?(base)
        end
      end
      (bundled.keys.map { |name| libs.join(name) } + [binary]).each do |path|
        out, err, status = Open3.capture3("codesign", "--force", "--sign", "-", path.to_s)
        raise "codesign #{path} failed: #{err}" unless status.success?
      end
    end

    unbundled = macho_dependencies(binary).reject do |dependency|
      dependency.start_with?("@loader_path/lib/") || system_dependency?(dependency)
    end
    bundled.each_key do |name|
      macho_dependencies(libs.join(name)).each do |dependency|
        next if system_dependency?(dependency)
        next if dependency.start_with?("@loader_path/") && bundled.key?(dependency.delete_prefix("@loader_path/"))
        unbundled << "#{name} -> #{dependency}"
      end
    end
    raise "Unbundled macOS dependencies: #{unbundled.uniq.join(', ')}" unless unbundled.empty?

    puts "bundle: #{bundled.size} macOS library(ies) under lib/"
  end

  def install_name_tool(*arguments)
    out, err, status = Open3.capture3("install_name_tool", *arguments.map(&:to_s))
    raise "install_name_tool #{arguments.join(' ')} failed: #{err}" unless status.success?
    out
  end

  # --- Linux ---------------------------------------------------------------

  def elf_dependencies(path)
    out, err, status = Open3.capture3("ldd", path.to_s)
    raise "ldd #{path} failed: #{err}" unless status.success?
    out.lines.filter_map do |line|
      match = line.match(/\A\s*(\S+)\s+=>\s+(\S+)/)
      match && [match[1], match[2]]
    end
  end

  def elf_needed(path)
    out, err, status = Open3.capture3("readelf", "-d", path.to_s)
    raise "readelf #{path} failed: #{err}" unless status.success?
    out.lines.filter_map { |line| line[/\(NEEDED\)\s+Shared library: \[(.+)\]/, 1] }
  end

  def bundle_linux(dist)
    binary = dist.join("porting")
    raise "Missing #{binary}" unless binary.file?
    libs = dist.join("lib")
    bundled = {}
    elf_dependencies(binary).each do |name, resolved|
      next if system_library?(name)
      raise "Missing dependency #{name} (#{resolved})" unless File.file?(resolved)
      bundled[name] = resolved
    end

    unless bundled.empty?
      FileUtils.mkdir_p(libs.to_s)
      bundled.each { |name, source| FileUtils.cp(File.realpath(source), libs.join(name).to_s) }
      patchelf("--set-rpath", "$ORIGIN/lib", binary)
      bundled.each_key { |name| patchelf("--set-rpath", "$ORIGIN", libs.join(name)) }
    end

    unbundled = elf_needed(binary).reject { |name| system_library?(name) || libs.join(name).file? }
    bundled.each_key do |name|
      elf_needed(libs.join(name)).each do |needed|
        next if system_library?(needed) || libs.join(needed).file?
        unbundled << "#{name} -> #{needed}"
      end
    end
    raise "Unbundled Linux dependencies: #{unbundled.uniq.join(', ')}" unless unbundled.empty?

    puts "bundle: #{bundled.size} Linux library(ies) under lib/"
  end

  def patchelf(*arguments)
    out, err, status = Open3.capture3("patchelf", *arguments.map(&:to_s))
    raise "patchelf #{arguments.join(' ')} failed: #{err}" unless status.success?
    out
  end

  # --- Windows -------------------------------------------------------------

  def pe_imports(path)
    data = File.binread(path.to_s)
    raise "#{path} is not a PE file" unless data.byteslice(0, 2) == "MZ"
    pe = data.byteslice(0x3C, 4).unpack1("V")
    raise "#{path} is not a PE file" unless data.byteslice(pe, 4) == "PE\0\0"
    count = data.byteslice(pe + 6, 2).unpack1("v")
    sections = pe + 24 + data.byteslice(pe + 20, 2).unpack1("v")
    optional = pe + 24
    directory = optional + (data.byteslice(optional, 2).unpack1("v") == 0x20b ? 112 : 96)
    import_rva = data.byteslice(directory + 8, 4).unpack1("V")
    regions = Array.new(count) do |index|
      offset = sections + index * 40
      virtual_size, virtual_address, raw_size, raw_pointer =
        data.byteslice(offset + 8, 16).unpack("V4")
      [virtual_address, [virtual_size, raw_size].max, raw_pointer]
    end
    to_offset = lambda do |rva|
      region = regions.find { |address, size, _| rva >= address && rva < address + size }
      raise "Cannot map RVA #{rva} in #{path}" unless region
      rva - region[0] + region[2]
    end
    names = []
    cursor = to_offset.call(import_rva)
    loop do
      descriptor = data.byteslice(cursor, 20)
      break if descriptor.nil? || descriptor.bytes.all?(&:zero?)
      name_rva = descriptor.byteslice(12, 4).unpack1("V")
      offset = to_offset.call(name_rva)
      names << data.byteslice(offset..).split("\0").first
      cursor += 20
    end
    names.compact
  end

  def bundle_windows(dist)
    binary = dist.join("porting.exe")
    raise "Missing #{binary}" unless binary.file?
    imports = pe_imports(binary)
    imports.each do |dll|
      next if system_dll?(dll)
      destination = dist.join(dll)
      next if destination.file?
      source = find_dll(dll)
      raise "Cannot find #{dll} to bundle" if source.nil?
      FileUtils.cp(source, destination.to_s)
    end
    missing = imports.reject { |dll| system_dll?(dll) || dist.join(dll).file? }
    raise "Unbundled Windows DLLs: #{missing.join(', ')}" unless missing.empty?
    puts "bundle: Windows DLLs next to porting.exe"
  end

  def find_dll(name)
    directories = ENV["PATH"].to_s.split(File::PATH_SEPARATOR)
    directories.each do |directory|
      candidate = File.join(directory, name)
      return candidate if File.file?(candidate)
    end
    nil
  end
end

if $PROGRAM_NAME == __FILE__
  begin
    ReleaseBundle.run(*ARGV)
  rescue StandardError => error
    warn "release bundle: #{error.message}"
    exit 1
  end
end
