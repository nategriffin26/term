# FluidAudio 0.18.5 for CocoaPods, built as Package.swift pins it (`traits: []`): ASR and VAD only. CocoaPods trunk stops
# at 0.7.8, and the podspec in FluidAudio's tag builds every subsystem (it defines TTS and Diarizer and bundles the LuxTTS
# G2P resources). This is that podspec without them; NeMo text processing, a SwiftPM binary target, is left out as it is
# there. Apps point at it from their Podfile: pod 'FluidAudio', :podspec => '<this directory>/FluidAudio.podspec'.
Pod::Spec.new do |spec|
  spec.name         = 'FluidAudio'
  spec.version      = '0.18.5'
  spec.summary      = 'Transcription and voice activity detection with Core ML on the Apple Neural Engine.'
  spec.homepage     = 'https://github.com/FluidInference/FluidAudio'
  spec.license      = { :type => 'Apache 2.0', :file => 'LICENSE' }
  spec.author       = { 'FluidInference' => 'info@fluidinference.com' }
  spec.source       = { :git => 'https://github.com/FluidInference/FluidAudio.git', :tag => "v#{spec.version}" }
  spec.ios.deployment_target = '17.0'
  spec.swift_versions = ['6.0']
  # Its sources use `package` access, which SwiftPM gives a package name and CocoaPods does not.
  spec.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'OTHER_SWIFT_FLAGS' => '$(inherited) -package-name FluidAudio' }

  spec.subspec 'FastClusterWrapper' do |wrapper|
    wrapper.requires_arc = false
    wrapper.source_files = 'Sources/FastClusterWrapper/**/*.{cpp,h,hpp}'
    wrapper.public_header_files = 'Sources/FastClusterWrapper/include/FastClusterWrapper.h'
    wrapper.private_header_files = 'Sources/FastClusterWrapper/fastcluster_internal.hpp'
    wrapper.header_mappings_dir = 'Sources/FastClusterWrapper'
    wrapper.pod_target_xcconfig = { 'CLANG_CXX_LANGUAGE_STANDARD' => 'c++17' }
  end

  spec.subspec 'MachTaskSelfWrapper' do |mach|
    mach.source_files = 'Sources/MachTaskSelfWrapper/**/*.{c,h}'
    mach.public_header_files = 'Sources/MachTaskSelfWrapper/include/MachTaskSelf.h'
    mach.header_mappings_dir = 'Sources/MachTaskSelfWrapper'
  end

  spec.subspec 'Core' do |core|
    core.dependency "#{spec.name}/FastClusterWrapper"
    core.dependency "#{spec.name}/MachTaskSelfWrapper"
    core.source_files = 'Sources/FluidAudio/**/*.swift'
    core.ios.frameworks = 'CoreML', 'AVFoundation', 'Accelerate', 'UIKit'
  end

  spec.default_subspecs = ['Core']
end
