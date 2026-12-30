#!/bin/bash
# Pass the macOS build products directory containing Qonversion.framework.
# Each process gets a synthetic home. Never use the caller's Documents folder.
set -euo pipefail
products="$(cd "${1:?missing macOS build products directory}" && pwd -P)"
test -f "$products/Qonversion.framework/Qonversion"
root="$(cd "$(dirname "$0")/../.." && pwd -P)"
work="$(mktemp -d "${TMPDIR:-/tmp}/fallback-read.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
work="$(cd "$work" && pwd -P)"
xcrun --sdk macosx clang -fobjc-arc -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
  -I"$root/Sources/Qonversion/Qonversion/Services/QONFallbackService" \
  -F"$products" -framework Qonversion -framework Foundation -Wl,-rpath,"$products" \
  -x objective-c -o "$work/check" - <<'OBJC'
#import <Foundation/Foundation.h>
#import "QONFallbackService.h"

int main(void) {
  @autoreleasepool {
    NSDictionary *env = NSProcessInfo.processInfo.environment;
    NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (![documents isEqualToString:[env[@"HOME"] stringByAppendingPathComponent:@"Documents"]]) {
      return 2;
    }
    @try {
      BOOL loaded = [[QONFallbackService new] obtainFallbackData] != nil;
      return loaded == [env[@"EXPECT_DATA"] boolValue] ? 0 : 1;
    } @catch (NSException *exception) {
      NSLog(@"Unexpected exception reading fallback: %@", exception.name);
      return 3;
    }
  }
}
OBJC

check() {
  env -i LLVM_PROFILE_FILE="$work/check.profraw" HOME="$work" CFFIXED_USER_HOME="$work" EXPECT_DATA="$1" "$work/check"
}
file=qonversion_ios_fallbacks.json
mkdir "$work/Documents"
check 0
# A directory passes fileExistsAtPath but cannot provide file data.
mkdir "$work/Documents/$file"
check 0
echo '{}' > "$work/$file"
check 1
rm "$work/$file"
rmdir "$work/Documents/$file"
echo '{}' > "$work/Documents/$file"
check 1
