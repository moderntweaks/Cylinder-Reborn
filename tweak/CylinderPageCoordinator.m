#import "CylinderPageCoordinator.h"

#import "CylinderPageContext.h"
#import "CylinderTransitionCoordinator.h"
#import "luastuff.h"
#import "tweak.h"

#import <objc/runtime.h>

/// Only one foreground folder can be swiped at a time; the generation rejects a completion from an invalidated session.
static __weak SBFolderView *CylinderActiveFolderView;
static __weak UIScrollView *CylinderActiveScrollView;
static uint32_t CylinderRandomSeed;
static NSUInteger CylinderCleanupGeneration;
static NSUInteger CylinderFrameGeneration;
static BOOL CylinderIdleCheckPending;

void CylinderFinishActiveFolderScroll(void)
{
    CylinderCleanupGeneration += 1;
    CylinderActiveFolderView = nil;

    NSMutableArray<SBIconListView *> *pages = [NSMutableArray array];
    [CylinderPageContext restoreAllContexts:pages];
    for (SBIconListView *listView in pages) [listView setIconsNeedLayout];

    CylinderTransitionPagesRestored();
}

static void CylinderScheduleIdleCheck(SBFolderView *folderView, NSUInteger session)
{
    if (CylinderIdleCheckPending) return;
    CylinderIdleCheckPending = YES;

    NSUInteger frame = CylinderFrameGeneration;
    __weak SBFolderView *weakFolderView = folderView;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(100 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        CylinderIdleCheckPending = NO;
        SBFolderView *strongFolderView = weakFolderView;
        if (!strongFolderView || CylinderActiveFolderView != strongFolderView) return;
        if (CylinderCleanupGeneration != session) return;

        // SpringBoard's own end-of-scrolling callback does not come after every swipe (iOS 27:
        // a slow drag released on a page boundary), so the page is also restored once frames
        // stop coming and the finger is off and the scroll view is not moving.
        UIScrollView *scrollView = CylinderActiveScrollView;
        BOOL moving = scrollView ? (scrollView.isTracking || scrollView.isDragging || scrollView.isDecelerating) : [strongFolderView isScrolling];
        if (CylinderFrameGeneration != frame || moving) {
            CylinderScheduleIdleCheck(strongFolderView, session);
        } else {
            CylinderFinishActiveFolderScroll();
        }
    });
}

static void CylinderBeginFolderScroll(SBFolderView *folderView, UIScrollView *scrollView) API_AVAILABLE(ios(11.0));
static void CylinderBeginFolderScroll(SBFolderView *folderView, UIScrollView *scrollView)
{
    CylinderFrameGeneration += 1;
    if (CylinderActiveFolderView == folderView) return;

    CylinderFinishActiveFolderScroll();
    CylinderActiveFolderView = folderView;
    CylinderActiveScrollView = scrollView;
    CylinderRandomSeed = arc4random();
    CylinderUpdateScreenMetrics();
    NSUInteger generation = ++CylinderCleanupGeneration;

    CylinderScheduleIdleCheck(folderView, generation);
    if (![folderView isScrolling]) return;

    __weak SBFolderView *weakFolderView = folderView;
    [folderView performWhenScrollingEndsUsingBlock:^{
        SBFolderView *strongFolderView = weakFolderView;
        if (!strongFolderView || CylinderActiveFolderView != strongFolderView) return;
        if (CylinderCleanupGeneration != generation) return;
        CylinderFinishActiveFolderScroll();
    }];
}

BOOL CylinderHandleLegacyFolderScroll(SBFolderView *folderView, SBIconScrollView *scrollView)
{
    CGRect visibleRect = scrollView.bounds;
    Class iconListViewClass = objc_getClass("SBIconListView");
    CylinderBeginFolderScroll(folderView, (UIScrollView *)scrollView);

    for (UIView *subview in scrollView.subviews) {
        if (![subview isMemberOfClass:iconListViewClass]) continue;

        SBIconListView *listView = (SBIconListView *)subview;
        CGRect frame = listView.frame;
        if (!CGRectIntersectsRect(visibleRect, frame)) {
            // A page that scrolled out of view returns to its layout until it is visible again.
            [[CylinderPageContext existingContextForPage:listView] restoreLayout];
            continue;
        }
        if (CGRectGetWidth(frame) <= 0) continue;

        CylinderPageContext *context = [CylinderPageContext contextForPage:listView];
        [context prepareForFrame];
        BOOL succeeded = manipulate(context, scrollView.contentOffset.x - CGRectGetMinX(frame), CylinderRandomSeed);
        [context finishFrame];
        if (!succeeded) return NO;
    }

    return YES;
}

BOOL CylinderHandleModernFolderScroll(SBFolderView *folderView, SBIconScrollView *scrollView)
{
    NSInteger leading;
    NSInteger trailing;
    [folderView getLeadingVisiblePageIndex:&leading trailingVisiblePageIndex:&trailing];

    if (leading == NSIntegerMax || trailing == NSIntegerMax || leading > trailing || trailing - leading > 16) return YES;

    CylinderBeginFolderScroll(folderView, (UIScrollView *)scrollView);
    CGFloat contentOffsetX = scrollView.contentOffset.x;

    for (NSInteger pageIndex = leading; pageIndex <= trailing; pageIndex++) {
        SBIconListView *listView = [folderView iconListViewForPageIndex:pageIndex];
        if (!listView || CGRectGetWidth(listView.bounds) <= 0) continue;

        CylinderPageContext *context = [CylinderPageContext contextForPage:listView];
        context.lastFrame = CylinderFrameGeneration;
        [context prepareForFrame];

        CGPoint nativePageOffset = [folderView _scrollOffsetForPageAtIndex:pageIndex];
        SBIconView *transitionTarget = CylinderTransitionTargetOnPage(listView);
        if (transitionTarget) {
            [context restoreLayout];
            CylinderTransitionCaptureBaseline(transitionTarget, nativePageOffset.x);
        }

        BOOL succeeded = manipulate(context, contentOffsetX - nativePageOffset.x, CylinderRandomSeed);
        [context finishFrame];
        if (!succeeded) return NO;

        if (transitionTarget) CylinderTransitionFollow(transitionTarget);
    }
    [CylinderPageContext restoreContextsOutsideFrame:CylinderFrameGeneration];
    CylinderTransitionFinishFrame(contentOffsetX, CGRectGetWidth(scrollView.bounds));

    return YES;
}
