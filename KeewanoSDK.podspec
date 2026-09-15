Pod::Spec.new do |s|
  s.name                  = 'KeewanoSDK'
  # Keep in step with KeewanoVersion.string (Sources/KeewanoSDK/Internal/KeewanoVersion.swift).
  s.version               = '1.0.0'
  s.summary               = 'Keewano analytics SDK for iOS — user-behavior data for the Keewano AI analyst.'
  s.description           = <<~DESC
    Native iOS analytics SDK for the Keewano platform. Performance-first: a compact binary wire
    format, double-buffered batching, durable offline-first storage and a background upload thread.
    Automatically captures app lifecycle, screen transitions, control taps, connectivity, memory
    warnings and crashes.
  DESC

  s.homepage              = 'https://www.keewano.com'
  s.documentation_url     = 'https://github.com/Keewano/keewano-ios-sdk#readme'
  s.license               = { :type => 'Apache-2.0', :file => 'LICENSE.md' }
  s.author                = { 'Keewano' => 'support@keewano.com' }

  # The public mirror. `pod spec lint` clones this at `:tag`, so a release is not lintable until the
  # tag exists there — cut the tag before publishing the pod, not after.
  s.source                = { :git => 'https://github.com/Keewano/keewano-ios-sdk.git', :tag => s.version.to_s }

  s.ios.deployment_target = '18.0'
  s.swift_versions        = ['6.0']

  # One module, mirroring the SwiftPM target: the public facade plus Internal/ and Platform/.
  s.source_files          = 'Sources/KeewanoSDK/**/*.swift'

  # Apple's privacy manifest. CocoaPods needs its own copy rule; the SwiftPM `resources:` declaration
  # does not apply here, and without this pods consumers ship with no manifest at all.
  s.resource_bundles      = { 'KeewanoSDK' => ['Sources/KeewanoSDK/PrivacyInfo.xcprivacy'] }

  # MetricKit needs no weak-linking: it arrived in iOS 13 and its diagnostic payloads in iOS 14, both
  # below the 18.0 deployment floor, so it is always present.
  s.frameworks            = 'Foundation', 'UIKit', 'Network', 'MetricKit'
end
