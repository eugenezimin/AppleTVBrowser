#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@class BrowserWebView;

NS_ASSUME_NONNULL_BEGIN

@interface BrowserDOMInteractionService : NSObject

- (CGPoint)DOMPointForCursorOrigin:(CGPoint)cursorOrigin
                            inView:(UIView *)containerView
                           webView:(BrowserWebView *)webView;
- (NSString *)evaluateResolvedElementJavaScriptAtPoint:(CGPoint)point
                                                webView:(BrowserWebView *)webView
                                                   body:(NSString *)body;
- (NSString *)evaluateEditableElementJavaScriptAtPoint:(CGPoint)point
                                                webView:(BrowserWebView *)webView
                                                   body:(NSString *)body;
- (NSString *)evaluateHoverStateJavaScriptAtPoint:(CGPoint)point
                                           webView:(BrowserWebView *)webView;
- (NSString *)javaScriptEscapedString:(NSString *)string;
- (NSDictionary *)videoInfoAtDOMPoint:(CGPoint)point
                               webView:(BrowserWebView *)webView;
- (NSDictionary *)linkInfoAtDOMPoint:(CGPoint)point
                              webView:(BrowserWebView *)webView;
- (NSDictionary *)directVideoInfoAtDOMPoint:(CGPoint)point
                                     webView:(BrowserWebView *)webView;
- (BOOL)isVideoActivationTargetAtDOMPoint:(CGPoint)point
                                   webView:(BrowserWebView *)webView;
- (BOOL)isVideoDismissTargetAtDOMPoint:(CGPoint)point
                                webView:(BrowserWebView *)webView;
- (BOOL)isElementMatchingSelector:(NSString *)selector
                       atDOMPoint:(CGPoint)point
                          webView:(BrowserWebView *)webView;
- (NSDictionary *)primedVideoInfoAtDOMPoint:(CGPoint)point
                                     webView:(BrowserWebView *)webView;
- (NSDictionary *)activateVideoTargetAtDOMPoint:(CGPoint)point
                                         webView:(BrowserWebView *)webView
                                         timeout:(NSTimeInterval)timeout;
- (void)resolveAndScrollContainerAtWebViewPoint:(CGPoint)webViewPoint
                                        webView:(BrowserWebView *)webView
                                          delta:(CGPoint)delta
                                     completion:(void (^ _Nullable)(BOOL hasDOMTarget, BOOL didMove))completion;
- (void)scrollActiveContainerByDelta:(CGPoint)delta
                             webView:(BrowserWebView *)webView
                          completion:(void (^ _Nullable)(BOOL hasDOMTarget, BOOL didMove))completion;
- (void)clearActiveScrollContainerInWebView:(BrowserWebView *)webView;
@end

NS_ASSUME_NONNULL_END
