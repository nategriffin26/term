# HexPipeline for apps that build with CocoaPods (an app can add it by path): the same sources Package.swift
# builds, Hex's steps from a speech model's text to the text it inserts, the cleanup tagger included.
Pod::Spec.new do |s|
  s.name           = 'HexPipeline'
  s.version        = '1.0.0'
  s.summary        = "Hex's dictation pipeline and cleanup tagger."
  s.homepage       = 'https://github.com/nategriffin26/term'
  s.license        = { :type => 'MIT', :file => 'NOTICE.md' }
  s.author         = 'nategriffin26'
  s.source         = { :git => 'https://github.com/nategriffin26/term.git' }
  s.platforms      = { :ios => '26.0' }
  s.swift_version  = '6.0'
  s.source_files   = 'Sources/HexPipeline/**/*.swift'
  # The cleanup tagger's download is a zip (`import zlib`).
  s.libraries      = 'z'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'SWIFT_COMPILATION_MODE' => 'wholemodule' }
end
