#!/bin/sh
set -e

if [[ -n $CI_ARCHIVE_PATH ]];
then
    cd ..
    # upload-symbols (Crashlytics 12.19+) needs DEVELOPER_DIR to locate Xcode on Xcode Cloud
    export DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
    # Firebase comes from Swift Package Manager; its checkout is in DerivedData.
    UPLOAD_SYMBOLS="$CI_DERIVED_DATA_PATH/SourcePackages/checkouts/firebase-ios-sdk/Crashlytics/upload-symbols"
    if [ ! -x "$UPLOAD_SYMBOLS" ]; then
        UPLOAD_SYMBOLS=$(find "$CI_DERIVED_DATA_PATH" -path '*/checkouts/firebase-ios-sdk/Crashlytics/upload-symbols' -type f -perm -u+x -print -quit 2>/dev/null || true)
    fi
    if [ -z "$UPLOAD_SYMBOLS" ]; then
        echo "warning: upload-symbols not found; skipping dSYM upload to Crashlytics"
        exit 0
    fi
    "$UPLOAD_SYMBOLS" \
        -gsp "$CI_PRIMARY_REPOSITORY_PATH/ios/Runner/GoogleService-Info.plist" \
        -p ios "$CI_ARCHIVE_PATH/dSYMs" \
        || echo "warning: dSYM upload to Crashlytics failed; continuing"
else
    echo "CI_ARCHIVE_PATH is not set. Skipping dSYM upload to FirebaseCrashlytics."
fi
