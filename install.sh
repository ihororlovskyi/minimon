#!/bin/sh
# Keep the entire program inside the function so a truncated curl pipe cannot run it.
minimon_install() {
  unset RUBYLIB RUBYOPT GEM_HOME GEM_PATH UNZIP UNZIPOPT ZIPINFO ZIPINFOOPT
  export LC_ALL=C
  umask 022
  exec /usr/bin/ruby --disable-gems - "$@" <<'RUBY'
require 'digest'
require 'fiddle'
require 'fileutils'
require 'json'
require 'open3'
require 'tmpdir'

USAGE = <<~HELP
  Usage: sh install.sh [install [VERSION] | update | uninstall | --help]
    install           Install latest if missing or newer (default).
                      It also replaces a release candidate of the same number.
    install v0.0.8    Install that exact version (also accepts 0.0.8).
    update            Same as install without a version.
    uninstall         Remove only MiniMon.app. Keep settings and permissions.

  Quit MiniMon first. Open it from Applications after installing.
  For Homebrew installations use brew upgrade/uninstall --cask minimon.
HELP
REPO = 'ihororlovskyi/minimon'
ROOT = '/Applications'
NAME = 'MiniMon.app'
# Releases up to 0.0.9 are named minimon.app. Use the name that is really on disk.
COPIES = -> { Dir.children(ROOT).select { |name| name.casecmp?(NAME) } }
copies = COPIES.call
abort "Found #{copies.sort.join(' and ')} in #{ROOT}. Keep one and retry." if copies.length > 1
APP = File.join(ROOT, copies.first || NAME)
VERSION = /\A(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\z/
MAX_BYTES = 32 * 1024 * 1024

def run(*args)
  output, error, status = Open3.capture3(*args)
  abort "#{args.first} failed: #{error.strip}" unless status.success?
  output
end

def guard_homebrew
  rooms = %w[/opt/homebrew/Caskroom /usr/local/Caskroom]
  rooms << File.join(ENV['HOMEBREW_PREFIX'], 'Caskroom') if ENV['HOMEBREW_PREFIX']
  ENV.fetch('PATH', '').split(':').uniq.each do |dir|
    next unless dir.start_with?('/')
    brew = File.join(dir, 'brew')
    next unless File.file?(brew) && File.executable?(brew)
    room = run(brew, '--caskroom').strip
    abort 'Cannot locate Homebrew Caskroom' unless room.start_with?('/')
    rooms << room
  end
  rooms.uniq.each do |room|
    %w[minimon sysbar chipbar].each do |name|
      path = File.join(room, name)
      next unless File.exist?(path) || File.symlink?(path)
      abort "Homebrew manages #{name}. Use brew upgrade --cask minimon or brew uninstall --cask minimon."
    end
  end
end

def bundle_version(app)
  abort "Refusing a symlink: #{app}" if File.symlink?(app)
  return unless File.exist?(app)
  plist = File.join(app, 'Contents/Info.plist')
  field = ->(key) { run('/usr/bin/plutil', '-extract', key, 'raw', plist).strip }
  unless field.call('CFBundleIdentifier') == 'com.ihororlovskyi.minimon' &&
         field.call('CFBundleExecutable') == 'minimon' &&
         File.executable?(File.join(app, 'Contents/MacOS/minimon'))
    abort "Not a MiniMon bundle: #{app}"
  end
  run('/usr/bin/codesign', '--verify', '--deep', '--strict', app)
  version = field.call('CFBundleShortVersionString')
  abort 'Unexpected bundle version' unless VERSION.match?(version)
  version
end

def download(url, path)
  run('/usr/bin/curl', '-q', '-fsSL', '--proto', '=https', '--proto-redir', '=https',
      '--max-filesize', MAX_BYTES.to_s, '--max-time', '120', '-o', path, url)
end

def release(tmp, requested)
  endpoint = requested ? "tags/v#{requested}" : 'latest'
  json = File.join(tmp, 'release.json')
  download("https://api.github.com/repos/#{REPO}/releases/#{endpoint}", json)
  data = JSON.parse(File.read(json))
  version = data.fetch('tag_name').delete_prefix('v')
  unless VERSION.match?(version) && data['tag_name'] == "v#{version}" &&
         (!requested || requested == version) && data['draft'] == false && data['prerelease'] == false
    abort 'Unexpected release tag or non-stable release'
  end
  name = "minimon-#{version}.zip"
  url = "https://github.com/#{REPO}/releases/download/v#{version}/#{name}"
  assets = data.fetch('assets').select { |a| a['name'] == name && a['browser_download_url'] == url }
  digest = assets.first&.fetch('digest', nil).to_s
  abort 'Missing or ambiguous GitHub SHA-256' unless assets.one? && /\Asha256:[a-f0-9]{64}\z/.match?(digest)
  [version, url, digest.delete_prefix('sha256:')]
end

# Never pass archive paths to the filesystem. Materialize only the known release
# files as plain bytes in a private directory, without ZIP permissions or links.
def extract(zip, tmp)
  names = run('/usr/bin/unzip', '-Z1', zip).lines.map(&:chomp)
  root = names.first.to_s.split('/').first
  abort 'Unexpected ZIP contents' unless [NAME, 'minimon.app'].include?(root)
  files = %w[Info.plist PkgInfo MacOS/minimon Resources/AppIcon.icns _CodeSignature/CodeResources]
  dirs = ['', 'Contents/', 'Contents/MacOS/', 'Contents/Resources/', 'Contents/_CodeSignature/']
         .map { |dir| "#{root}/#{dir}" }
  paths = files.map { |f| "#{root}/Contents/#{f}" }
  abort 'Unexpected ZIP contents' unless names.sort == (paths + dirs).sort
  listing = run('/usr/bin/unzip', '-Z', '-l', zip)
  abort 'Unexpected ZIP file type' unless listing.lines.grep(/\A-/).length == paths.length &&
                                          listing.lines.grep(/\Ad/).length == dirs.length
  paths.each do |entry|
    dest = File.join(tmp, entry)
    FileUtils.mkdir_p(File.dirname(dest))
    ok = system('/usr/bin/unzip', '-p', zip, entry, out: dest, rlimit_fsize: MAX_BYTES)
    abort "Cannot extract #{entry}" unless ok
    File.chmod(entry.end_with?('/MacOS/minimon') ? 0755 : 0644, dest)
  end
  File.join(tmp, root)
end

# Darwin renamex_np commits in one operation on the same volume. With SWAP,
# the old app moves into the private staging directory only on success.
def commit(source, dest, swap: false)
  pointer = Fiddle::TYPE_VOIDP
  rename = Fiddle::Function.new(Fiddle::Handle::DEFAULT['renamex_np'],
                                [pointer, pointer, Fiddle::TYPE_INT], Fiddle::TYPE_INT)
  flags = swap ? 0x02 : 0x04 # RENAME_SWAP / RENAME_EXCL
  return if rename.call(source, dest, flags).zero?
  raise SystemCallError.new('Cannot move MiniMon', Fiddle.last_error)
end

# Moves the installed app to `moved`. The last check and the move are two steps, so look
# at what was really moved out. Never delete another bundle: keep it under its own name,
# or in the temporary folder, which stays until the bundle is identified.
def displace(source, dest, moved, original, swap: false)
  $keep = moved
  begin
    commit(source, dest, swap: swap)
  rescue SystemCallError
    $keep = nil
    raise
  end
  stat = File.lstat(moved)
  if [stat.dev, stat.ino] == original.last(2)
    $keep = nil
    return
  end
  kept = File.join(ROOT, "minimon-recovered-#{Process.pid}.app")
  begin
    commit(moved, kept)
    $keep = nil
  rescue SystemCallError
    kept = moved
  end
  abort "Installation changed. The app found there is kept as #{kept}."
end

# A swap keeps the old directory name, so give the installed app its current one.
# As in `displace`, check what was really moved, and put another bundle back.
def rename_installed(identity)
  target = File.join(ROOT, NAME)
  return target if APP == target
  begin
    commit(APP, target)
  rescue SystemCallError => error
    warn "Could not rename #{APP} to #{NAME} (#{error.message}). The app works under the old name."
    return APP
  end
  stat = File.lstat(target)
  return target if [stat.dev, stat.ino] == identity
  kept = APP
  begin
    commit(target, APP)
  rescue SystemCallError
    kept = target
  end
  abort "Installation changed. The app found there is kept as #{kept}."
end

def clean_up(dir)
  FileUtils.remove_entry(dir)
rescue SystemCallError => error
  warn "Could not remove the temporary folder #{dir} (#{error.message}). Delete it by hand."
end

# A local release candidate carries the number of its stable release and is older than it.
def candidate?
  plist = File.join(APP, 'Contents/Info.plist')
  Open3.capture3('/usr/bin/plutil', '-extract', 'AppPrerelease', 'raw', plist).last.success?
end

def installation
  version = bundle_version(APP)
  return unless version
  stat = File.lstat(APP)
  [version, stat.dev, stat.ino]
end

def check_destination(original)
  guard_homebrew
  executable = File.join(APP, 'Contents/MacOS/minimon')
  running = run('/bin/ps', '-ax', '-o', 'comm=').lines.any? { |line| line.strip.casecmp?(executable) }
  abort 'Quit MiniMon and retry.' if running
  abort 'Installation changed during download' unless installation == original &&
                                                    COPIES.call == (original ? [File.basename(APP)] : [])
end

def main
  command = ARGV.shift || 'install'
  if %w[-h --help help].include?(command)
    puts USAGE
    return
  end
  requested = ARGV.shift&.delete_prefix('v') if command == 'install'
  abort USAGE unless %w[install update uninstall].include?(command) && ARGV.empty? &&
                     (!requested || VERSION.match?(requested))
  abort 'Run as your normal macOS user without sudo.' if Process.uid.zero?
  guard_homebrew
  unless command == 'uninstall'
    major = run('/usr/bin/sw_vers', '-productVersion').to_i
    arm = run('/usr/sbin/sysctl', '-n', 'hw.optional.arm64').strip
    abort 'Requires macOS 14 or later on Apple Silicon.' unless major >= 14 && arm == '1'
  end
  original = installation
  current = original&.first
  if command == 'uninstall' && !current
    puts 'MiniMon is not installed.'
    return
  end
  tmp = Dir.mktmpdir('.minimon-', ROOT)
  begin
    if command == 'uninstall'
      check_destination(original)
      previous = File.join(tmp, 'previous.app')
      displace(APP, previous, previous, original)
      puts 'Removed MiniMon. Settings were preserved.'
      return
    end
    version, url, digest = release(tmp, requested)
    order = current && (current.split('.').map(&:to_i) <=> version.split('.').map(&:to_i))
    if !requested && current && (order > 0 || (order == 0 && !candidate?))
      # Finish a rename that failed during an earlier update.
      unless File.basename(APP) == NAME
        check_destination(original)
        rename_installed(original.last(2))
      end
      puts "MiniMon #{current} is up to date."
      return
    end
    zip = File.join(tmp, 'release.zip')
    download(url, zip)
    abort 'ZIP SHA-256 mismatch' unless Digest::SHA256.file(zip).hexdigest == digest
    staged = extract(zip, tmp)
    abort 'Bundle version mismatch' unless bundle_version(staged) == version
    check_destination(original)
    stat = File.lstat(staged)
    original ? displace(staged, APP, staged, original, swap: true) : commit(staged, APP)
    puts "Installed MiniMon #{version}. Open #{rename_installed([stat.dev, stat.ino])}."
  ensure
    clean_up(tmp) unless $keep
  end
end

begin
  main
rescue StandardError => error
  abort "MiniMon: #{error.message}"
end
RUBY
}
{ minimon_install "$@"; }
