#import "RLBuildInfo.h"
#include "RLGeneratedBuildMetadata.h"

#ifndef RL_GIT_COMMIT_SHORT
#define RL_GIT_COMMIT_SHORT ""
#endif

__attribute__((visibility("hidden")))
NSString *RLEmbeddedGitCommitShort(void) {
    return @RL_GIT_COMMIT_SHORT;
}
