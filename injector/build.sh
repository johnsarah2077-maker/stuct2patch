#!/bin/zsh
# build.sh - builds the app (arm64e) for the test devices; prints only errors and the result line
cd "$(dirname "$0")"

xcodebuild -project inject.xcodeproj -scheme inject -configuration Debug -sdk iphoneos -derivedDataPath build \
  DEVELOPMENT_TEAM=${TEAM:-76QDYF5NP6} PRODUCT_BUNDLE_IDENTIFIER=${BID:-com.sociart.dylibinjector} ARCHS=arm64e ONLY_ACTIVE_ARCH=NO \
  -allowProvisioningUpdates build 2>&1 | grep -E " error:|BUILD (SUCCEEDED|FAILED)"
