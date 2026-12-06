# Run by the scheduled `grubruby-release-watch` Buildkite pipeline:
# adds new Ruby releases to master, and tags a release once things have been quiet.
# Run it from the repository root: `ruby tools/check_releases.rb`.
#
# DRY_RUN set to any value commits and tags locally without pushing, RELEASE_QUIET_MINUTES=0 skips the cooldown.

require 'date'
require 'digest'
require 'json'
require 'net/http'
require 'open3'
require 'shellwords'

require_relative 'util'

# Lists every tarball on cache.ruby-lang.org with its SHA256 as soon as it is uploaded.
INDEX_URL      = 'https://cache.ruby-lang.org/pub/ruby/index.txt'
RUBIES_PATH    = 'tools/rubies.json'
CHANGELOG_PATH = 'CHANGELOG.md'
UNRELEASED     = '## [Unreleased]'
REMOTE         = 'git@github.com:kaspergrubbe/grubruby-jemalloc.git'

# We build a Ruby series when there is a ruby-X.Y folder with its Dockerfile, e.g. ["3.2", "3.3", "3.4", "4.0"].
SUPPORTED_SERIES = Dir.glob('ruby-*/').map { |dir| dir.delete_prefix('ruby-').delete_suffix('/') }

# Only bot-style "Added Ruby" lines trigger an automatic release, so keep these two in sync.
NEW_RUBY_ENTRY = /^- Added Ruby \d+\.\d+\.\d+\b/

def changelog_entry(release)
  "- Added Ruby #{release['version']}"
end

def http_get(url)
  $logger.info "Downloading #{url}"
  response = Net::HTTP.get_response(URI(url))
  abort "GET #{url} failed with #{response.code}" unless response.is_a?(Net::HTTPSuccess)

  response.body
end

# Starts a group in the Buildkite log, `+++` keeps it expanded (`---` would collapse it).
def section(title)
  puts "+++ #{title}"
end

def series(version)
  version.split('.')[0..1].join('.')
end

def newest_in_series(versions, series_name)
  versions.select { |version| series(version) == series_name }.max_by { |version| Gem::Version.new(version) }
end

# The .tar.xz of every stable release in index.txt, previews and release candidates are skipped.
# index.txt is tab separated: name, url, sha1, sha256, sha512.
def ruby_releases
  releases = http_get(INDEX_URL).lines.drop(1).filter_map do |line|
    name, url, _sha1, sha256, = line.chomp.split("\t")
    version = name.to_s.delete_prefix('ruby-')
    next unless version.match?(/\A\d+\.\d+\.\d+\z/) && url.to_s.end_with?('.tar.xz')

    { 'version' => version, 'url' => url, 'sha256' => sha256 }
  end
  $logger.info "cache.ruby-lang.org lists #{releases.size} stable Ruby releases"

  releases
end

def verified_sha256(release)
  version  = release['version']
  expected = release['sha256']
  abort "index.txt has no sha256 for #{version}" if expected.to_s.empty?

  sha256 = Digest::SHA256.hexdigest(http_get(release['url']))
  abort "SHA256 mismatch for #{version}: index.txt says #{expected}, tarball is #{sha256}" unless sha256 == expected
  $logger.info "SHA256 matches index.txt: #{sha256}"

  sha256
end

# A new Ruby uses the same Rails app as the newest Ruby in its series, or as the newest Ruby overall for a new series.
def add_ruby(version, sha256)
  rubies        = JSON.parse(File.read(RUBIES_PATH)).sort_by { |ruby| Gem::Version.new(ruby['version']) }
  same_series   = rubies.select { |ruby| series(ruby['version']) == series(version) }
  rails_version = (same_series.last || rubies.last)['rails']
  rubies << { 'version' => version, 'sha256' => sha256, 'rails' => rails_version }

  write_rubies(rubies)
end

# Sorted by version with one Ruby per line, so every new release is a one line diff.
def write_rubies(rubies)
  lines = rubies.sort_by { |ruby| Gem::Version.new(ruby['version']) }.map { |ruby| "  #{JSON.generate(ruby)}" }

  File.write(RUBIES_PATH, "[\n#{lines.join(",\n")}\n]\n")
end

# CHANGELOG.md split at every `## ` heading: the header, the `## [Unreleased]` section, and the releases.
def changelog_sections
  header, unreleased, *released = File.read(CHANGELOG_PATH).split(/^(?=## )/)
  abort "CHANGELOG.md has no `#{UNRELEASED}` section at the top" unless unreleased&.start_with?(UNRELEASED)

  [header, unreleased, released]
end

def write_changelog(header, unreleased, released)
  File.write(CHANGELOG_PATH, [header, unreleased, *released].join)
end

# Adds the entry at the top of `### Added` under `## [Unreleased]`.
def add_to_changelog(entry)
  header, unreleased, released = changelog_sections
  unless unreleased.include?("### Added\n")
    unreleased = unreleased.sub(/\A#{Regexp.escape(UNRELEASED)}\n+/, "#{UNRELEASED}\n\n### Added\n\n")
  end

  write_changelog(header, unreleased.sub("### Added\n", "### Added\n#{entry}\n"), released)
end

# A release is new when we build its series, and it is newer than the newest Ruby we have in that series.
# A series we have no Rubies for yet gets all of its releases.
def new_release?(version, known_versions)
  return false unless SUPPORTED_SERIES.include?(series(version))

  newest = newest_in_series(known_versions, series(version))
  return true if newest.nil?

  Gem::Version.new(version) > Gem::Version.new(newest)
end

# Adds new Ruby releases to rubies.json and CHANGELOG.md, and returns the added versions.
def add_new_releases
  $logger.info "We build Ruby #{SUPPORTED_SERIES.join(', ')} (from the ruby-X.Y folders)"
  known_versions   = JSON.parse(File.read(RUBIES_PATH)).map { |ruby| ruby['version'] }
  releases         = ruby_releases
  release_versions = releases.map { |release| release['version'] }

  SUPPORTED_SERIES.each do |series_name|
    newest_release = newest_in_series(release_versions, series_name)
    newest_known   = newest_in_series(known_versions, series_name)
    $logger.info "Ruby #{series_name}: newest release is #{newest_release || 'none'}, newest in rubies.json is #{newest_known || 'none'}"
  end

  new_releases = releases.select { |release| new_release?(release['version'], known_versions) }
  new_releases.sort_by { |release| Gem::Version.new(release['version']) }.map do |release|
    version = release['version']
    $logger.info "New Ruby release: #{version}"

    add_ruby(version, verified_sha256(release))
    add_to_changelog(changelog_entry(release))
    version
  end
end

# True only when the `## [Unreleased]` CHANGELOG section has a new Ruby in it, and rubies.json/CHANGELOG.md
# have been quiet for RELEASE_QUIET_MINUTES, so a batch of Ruby releases ships together.
# Other changes under `## [Unreleased]` never trigger a release, they ship along with the next new Ruby.
def releasable?
  _, unreleased, = changelog_sections

  unless unreleased.match?(NEW_RUBY_ENTRY)
    $logger.info 'No new Rubies under `## [Unreleased]` in CHANGELOG.md, nothing to release'
    return false
  end
  $logger.info 'Found new Rubies under `## [Unreleased]` in CHANGELOG.md'

  quiet_minutes = Integer(ENV.fetch('RELEASE_QUIET_MINUTES', '5'))
  _, last_change, = git('log', '-1', '--format=%ct', '--', RUBIES_PATH, CHANGELOG_PATH)
  waited = ((Time.now - Time.at(Integer(last_change))) / 60).floor

  if waited < quiet_minutes
    $logger.info "Last change was #{waited} minutes ago, waiting until it has been #{quiet_minutes} minutes"
    return false
  end
  $logger.info "Last change was #{waited} minutes ago, the #{quiet_minutes} minute cooldown has passed, time to release"

  true
end

def latest_release_number
  _, tags, = git('tag', '--list', 'v*')
  latest   = tags.split.grep(/\Av\d+\z/).map { |tag_name| tag_name.delete_prefix('v').to_i }.max
  abort 'No vXXXX tags found, run `git fetch --tags`' unless latest

  latest
end

# Turns `## [Unreleased]` into `## [XXXX] YYYY-MM-DD`, so the tagged commit has no `## [Unreleased]`.
def date_unreleased_section(number)
  $logger.info "Dating `## [Unreleased]` as `## [#{number}]` in CHANGELOG.md"
  header, unreleased, released = changelog_sections
  dated = unreleased.sub(UNRELEASED, "## [#{number}] #{Date.today.iso8601}")

  write_changelog(header, dated, released)
end

# Adds a new empty `## [Unreleased]` above the newest release, after it has been tagged.
def add_unreleased_section
  $logger.info 'Adding a new empty `## [Unreleased]` to CHANGELOG.md'
  header, *released = File.read(CHANGELOG_PATH).split(/^(?=## )/)

  write_changelog(header, "#{UNRELEASED}\n\n", released)
end

def dry_run?
  !ENV['DRY_RUN'].nil?
end

# Commits and tags as the bot, unsigned, whatever the local git config says.
def git(*args)
  run_command([
    'git',
    '-c', 'user.name=Grubruby Release Bot',
    '-c', 'user.email=git@kaspergrubbe.com',
    '-c', 'commit.gpgsign=false',
    '-c', 'tag.gpgsign=false',
    *args
  ].shelljoin)
end

def commit(message, *paths)
  $logger.info "Committing \"#{message}\""
  git('commit', '--quiet', '-m', message, '--', *paths)
end

def tag(tag_name)
  $logger.info "Tagging #{tag_name}"
  git('tag', '--annotate', '--message', tag_name, tag_name)
end

# Pushes the checked out commit (and tag) to master, rejected if master has moved since Buildkite checked it out.
def push(tag_name = nil)
  args = ['push', '--atomic', 'origin', 'HEAD:master', tag_name].compact

  if dry_run?
    $logger.info "DRY_RUN: would run git #{args.join(' ')}"
  else
    $logger.info "Running git #{args.join(' ')}"
    git(*args)
  end
end

# Loads the deploy key from Buildkite Secrets into an in-memory ssh-agent, never onto disk.
def with_deploy_key
  if dry_run?
    $logger.info 'DRY_RUN: skipping the deploy key, nothing will be fetched or pushed'
    return yield
  end

  _, agent, = run_command('ssh-agent -s')
  ENV.update(agent.scan(/(SSH_AUTH_SOCK|SSH_AGENT_PID)=([^;]+);/).to_h)
  agent_pid = Integer(ENV['SSH_AGENT_PID'])

  # Not run_command, it logs stdout with DEBUG=1, and stdout is the private key.
  key, status = Open3.capture2('buildkite-agent', 'secret', 'get', 'GRUBRUBY_DEPLOY_KEY')
  abort 'Could not read the GRUBRUBY_DEPLOY_KEY secret' unless status.success?
  run_command('ssh-add -', key)
  $logger.info 'Loaded the deploy key into ssh-agent'

  yield
ensure
  Process.kill('TERM', agent_pid) if agent_pid
end

section 'Load the deploy key'
with_deploy_key do
  section 'Fetch tags'
  if dry_run?
    $logger.info 'DRY_RUN: using local tags, nothing fetched'
  else
    git('remote', 'set-url', 'origin', REMOTE)
    git('fetch', '--tags', '--force', 'origin')
    $logger.info "Fetched tags from #{REMOTE}"
  end
  $logger.info "Latest release is v#{latest_release_number}"

  section 'Look for new Ruby releases'
  added = add_new_releases
  if added.any?
    commit("Add Ruby #{added.join(', ')}", RUBIES_PATH, CHANGELOG_PATH)
    push

    message = "Added Ruby #{added.join(', ')} to Grubruby, it ships in the next release"
    if dry_run?
      $logger.info "DRY_RUN: would notify \"#{message}\""
    else
      notify(message)
    end
  else
    $logger.info 'No new Ruby releases'
  end

  section 'Check whether to release'
  if releasable?
    number   = latest_release_number + 1
    tag_name = "v#{number}"

    section "Release #{tag_name}"
    date_unreleased_section(number)
    commit("Update for #{number}", CHANGELOG_PATH)
    tag(tag_name)

    # [skip ci], Buildkite has nothing to build for an empty changelog section, the tag builds the release.
    add_unreleased_section
    commit('Add [Unreleased] to CHANGELOG.md [skip ci]', CHANGELOG_PATH)
    push(tag_name)
  end
end
