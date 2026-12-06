# Sends a Telegram message that Grubruby VERSION=vXXXX (or BUILDKITE_TAG) is released.
# Run by the "Notify release" Buildkite step once every image is pushed.

require_relative 'vars'
require_relative 'util'
require_relative 'helpers'

tag_name = "v#{@grubruby.version}"
added    = added_rubies(@grubruby.version)
rubies   = added.any? ? "new Ruby #{added.join(', ')}" : "#{@supported_versions.size} Ruby images"

notify("Grubruby #{tag_name} released with #{rubies}: https://github.com/#{@grubruby.repo_owner}/#{@grubruby.repo_name}/releases/tag/#{tag_name}")
