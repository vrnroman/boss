# Sourced by build-app.sh and test.sh. Picks an SDK this Command-Line-Tools-only Mac can build against.
# From the macOS 27 SDK on, SwiftUI's @State is a macro whose compiler plugin ships only with Xcode,
# so without Xcode the build falls back to the newest older SDK the CLT still carries.
if [ -z "${SDKROOT:-}" ]; then
  CLT=/Library/Developer/CommandLineTools
  if [ "$(xcode-select -p 2>/dev/null)" = "$CLT" ] && [ ! -e "$CLT/usr/lib/swift/host/plugins/libSwiftUIMacros.dylib" ]; then
    for sdk in $(ls -d "$CLT"/SDKs/MacOSX[0-9]*.[0-9]*.sdk 2>/dev/null | sort -t X -k 2 -V -r); do
      if ! grep -qs "public macro State()" "$sdk/System/Library/Frameworks/SwiftUICore.framework/Versions/A/Modules/SwiftUICore.swiftmodule/arm64e-apple-macos.swiftinterface"; then
        SDKROOT="$sdk"; export SDKROOT; break
      fi
    done
  fi
fi
