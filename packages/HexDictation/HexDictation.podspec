# HexDictation for apps that build with CocoaPods (an app can add it by path): the same sources Package.swift
# builds, Hex's speech engines and one call from samples to the text Hex inserts.
Pod::Spec.new do |s|
  s.name           = 'HexDictation'
  s.version        = '1.0.0'
  s.summary        = "Hex's on-device dictation: Parakeet and Apple Speech, then Hex's pipeline."
  s.homepage       = 'https://github.com/nategriffin26/term'
  s.license        = { :type => 'MIT', :file => 'NOTICE.md' }
  s.author         = 'nategriffin26'
  s.source         = { :git => 'https://github.com/nategriffin26/term.git' }
  s.platforms      = { :ios => '26.0' }
  s.swift_version  = '6.0'
  s.source_files   = 'Sources/HexDictation/**/*.swift'
  s.dependency 'HexPipeline'
  # FluidAudio.podspec beside this one: ASR only, as Package.swift pins it.
  s.dependency 'FluidAudio', '0.18.5'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'SWIFT_COMPILATION_MODE' => 'wholemodule' }
end
