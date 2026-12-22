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
    install           Install the latest stable Minimon (default).
    install v0.0.8    Install that exact version (also accepts 0.0.8).
    update            Install latest if missing or newer.
    uninstall         Remove only minimon.app. Keep settings and permissions.

  Quit Minimon first. Open it from Applications after installing.
  For Homebrew installations use brew upgrade/uninstall --cask minimon.
HELP
REPO = 'ihororlovskyi/minimon'
ROOT = '/Applications'
APP = File.join(ROOT, 'minimon.app')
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
  if ENV.fetch('PATH', '').split(':').any? { |dir| dir.start_with?('/') && File.executable?(File.join(dir, 'brew')) }
    room = run('brew', '--caskroom').strip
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
    abort "Not a Minimon bundle: #{app}"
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
  files = %w[Info.plist PkgInfo MacOS/minimon Resources/AppIcon.icns _CodeSignature/CodeResources]
  dirs = %w[minimon.app/ minimon.app/Contents/ minimon.app/Contents/MacOS/
            minimon.app/Contents/Resources/ minimon.app/Contents/_CodeSignature/]
  paths = files.map { |f| "minimon.app/Contents/#{f}" }
  names = run('/usr/bin/unzip', '-Z1', zip).lines.map(&:chomp)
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
  File.join(tmp, 'minimon.app')
end

# Darwin renamex_np commits in one operation on the same volume. With SWAP,
# the old app moves into the private staging directory only on success.
def commit(source, dest, swap: false)
  pointer = Fiddle::TYPE_VOIDP
  rename = Fiddle::Function.new(Fiddle::Handle::DEFAULT['renamex_np'],
                                [pointer, pointer, Fiddle::TYPE_INT], Fiddle::TYPE_INT)
  flags = swap ? 0x02 : 0x04 # RENAME_SWAP / RENAME_EXCL
  return if rename.call(source, dest, flags).zero?
  raise SystemCallError.new('Cannot move Minimon', Fiddle.last_error)
end

def check_destination(current)
  guard_homebrew
  abort 'Installation changed during download' unless bundle_version(APP) == current
  return unless current
  executable = File.join(APP, 'Contents/MacOS/minimon')
  running = run('/bin/ps', '-ax', '-o', 'comm=').lines.any? { |line| line.strip.casecmp?(executable) }
  abort 'Quit Minimon and retry.' if running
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
  current = bundle_version(APP)
  if command == 'uninstall' && !current
    puts 'Minimon is not installed.'
    return
  end
  Dir.mktmpdir('.minimon-', ROOT) do |tmp|
    if command == 'uninstall'
      check_destination(current)
      commit(APP, File.join(tmp, 'previous.app'))
      puts 'Removed Minimon. Settings were preserved.'
      return
    end
    version, url, digest = release(tmp, requested)
    if !requested && current && (current.split('.').map(&:to_i) <=> version.split('.').map(&:to_i)) >= 0
      puts "Minimon #{current} is up to date."
      return
    end
    zip = File.join(tmp, 'release.zip')
    download(url, zip)
    abort 'ZIP SHA-256 mismatch' unless Digest::SHA256.file(zip).hexdigest == digest
    staged = extract(zip, tmp)
    abort 'Bundle version mismatch' unless bundle_version(staged) == version
    check_destination(current)
    commit(staged, APP, swap: !current.nil?)
    puts "Installed Minimon #{version}. Open #{APP}."
  end
end

begin
  main
rescue StandardError => error
  abort "Minimon: #{error.message}"
end
RUBY
}
minimon_install "$@"
