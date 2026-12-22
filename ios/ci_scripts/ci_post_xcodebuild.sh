#!/bin/sh
set -e

if [[ -n $CI_ARCHIVE_PATH ]];
then
    cd ..
    # upload-symbols (Crashlytics 12.19+) needs DEVELOPER_DIR to locate Xcode on Xcode Cloud
    export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
    "$CI_PRIMARY_REPOSITORY_PATH/ios/Pods/FirebaseCrashlytics/upload-symbols" \
        -gsp "$CI_PRIMARY_REPOSITORY_PATH/ios/Runner/GoogleService-Info.plist" \
        -p ios "$CI_ARCHIVE_PATH/dSYMs" \
        || echo "warning: dSYM upload to Crashlytics failed; continuing"
else
    echo "CI_ARCHIVE_PATH is not set. Skipping dSYM upload to FirebaseCrashlytics."
fi
