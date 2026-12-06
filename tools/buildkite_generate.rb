require_relative 'vars'

# Release (tag) builds go ahead of branch builds that are waiting for an agent, Buildkite runs higher priorities first.
PRIORITY = ENV['BUILDKITE_TAG'].to_s.empty? ? 0 : 10

def buildkite_ruby_step(ruby_version, index)
  web_port = 3500 + index

  <<-RUBY
  - command: ruby tools/test.rb #{ruby_version}
    label: Ruby #{ruby_version}
    env:
      WEB_PORT: #{web_port}
      VERSION: v0000
    key: "#{step_key(ruby_version)}"
    priority: #{PRIORITY}
    retry:
      automatic:
        - exit_status: "*"
          limit: 2

  RUBY
end

def buildkite_push(ruby_versions)
  depends_on_keys = ruby_versions.map { |v| "      - \"#{step_key(v)}\"" }.join("\n")

  <<-RUBY
  - label: "Build & Push"
    command: ruby tools/build.rb build push
    key: "build-push"
    depends_on:
#{depends_on_keys}
    if: build.tag != null
    priority: #{PRIORITY}
    env:
      DEBUG: "1"
    plugins:
      - docker-login#v3.1.0:
          username: grubautomated
          password-env: GRUBAUTOMATED_DOCKER_LOGIN_PASSWORD

  - label: "Notify release"
    command: ruby tools/notify_release.rb
    depends_on: "build-push"
    if: build.tag != null
    priority: #{PRIORITY}
    soft_fail: true
  RUBY
end

def step_key(key)
  # Step keys may only contain alphanumeric characters, underscores, dashes and colons
  key.gsub('.', '-')
end

case ARGV.first
when nil
  puts 'buildkite_generate.rb'
  puts 'prints buildkite configurations for Grubruby'
  puts ''
  puts '-minor: prints a configuration for all minor versions of Ruby'
  puts '-major: prints a configuration for all major versions of Ruby'

  exit(1)
when '-minor'
  puts 'steps:'

  # Buildkite step for each version:
  versions = @supported_versions.map(&:first)

  versions.each_with_index do |version, index|
    puts buildkite_ruby_step(version, index)
  end
  puts buildkite_push(versions)
when '-major'
  puts 'steps:'

  # Buildkite step for each major version:
  versions = @supported_versions.map(&:first).map do |version|
    major, minor, = version.split('.')
    "#{major}.#{minor}"
  end.uniq

  versions.each_with_index do |version, index|
    puts buildkite_ruby_step(version, index)
  end
  puts buildkite_push(versions)
end
