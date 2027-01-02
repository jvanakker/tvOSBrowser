#import "BrowserDOMInteractionService.h"

#import "BrowserWebView.h"

static NSString * const kInteractiveElementSelector = @"a, button, input, textarea, select, option, label, summary, [role='button'], [onclick], [tabindex]";
static NSString * const kEditableElementSelector = @"input, textarea, select, [contenteditable='true'], [contenteditable=''], [contenteditable]";

static NSString * const kPointerEventScript =
    @"function dispatchPointerEvent(target, type, buttons, related) {"
        "if (!target) return;"
        "var view = target.ownerDocument.defaultView;"
        "if (!view) return;"
        "var pointer = type.indexOf('pointer') === 0;"
        "var Constructor = pointer ? view.PointerEvent : view.MouseEvent;"
        "if (!Constructor) return;"
        "var options = { bubbles: true, cancelable: true, composed: true, view: view,"
            "clientX: eventX, clientY: eventY, screenX: x, screenY: y, buttons: buttons,"
            "button: pointer && type !== 'pointerdown' && type !== 'pointerup' ? -1 : 0,"
            "pointerId: 1, pointerType: 'mouse', isPrimary: true, detail: type === 'click' ? 1 : 0,"
            "relatedTarget: related && related.ownerDocument === target.ownerDocument ? related : null };"
        "target.dispatchEvent(new Constructor(type, options));"
    "}";

static NSString * const kClickScript =
    @"function dispatchClick(target, focusTarget) {"
        "if (!target || (focusTarget.matches && focusTarget.matches(':disabled'))) return;"
        "try { if (focusTarget.focus) focusTarget.focus(); } catch (error) {}"
        "dispatchPointerEvent(target, 'pointerdown', 1);"
        "dispatchPointerEvent(target, 'mousedown', 1);"
        "dispatchPointerEvent(target, 'pointerup', 0);"
        "dispatchPointerEvent(target, 'mouseup', 0);"
        "dispatchPointerEvent(target, 'click', 0);"
    "}";

@implementation BrowserDOMInteractionService

- (CGPoint)DOMPointForCursorOrigin:(CGPoint)cursorOrigin
                            inView:(UIView *)containerView
                           webView:(BrowserWebView *)webView {
    CGPoint point = [containerView convertPoint:cursorOrigin toView:webView];
    if (point.y < 0.0) {
        return point;
    }

    NSInteger displayWidth = [[webView stringByEvaluatingJavaScriptFromString:@"window.innerWidth"] integerValue];
    if (displayWidth <= 0) {
        return point;
    }

    CGFloat scale = CGRectGetWidth([webView frame]) / (CGFloat)displayWidth;
    if (scale <= 0.0) {
        return point;
    }

    point.x /= scale;
    point.y /= scale;
    return point;
}

- (NSString *)resolvedElementScriptAtPoint:(CGPoint)point webViewWidth:(CGFloat)webViewWidth body:(NSString *)body {
    return [NSString stringWithFormat:
                        @"(function(){"
                        "var x=%.17g, y=%.17g, width=%.17g;"
                        "if (width > 0 && window.innerWidth > 0) {"
                            "var scale = width / window.innerWidth;"
                            "x /= scale; y /= scale;"
                        "}"
                        "x = Math.round(x); y = Math.round(y);"
                        // Keep page coordinates for hit testing and frame-local coordinates for events.
                        "var eventX = x, eventY = y;"
                        "var interactiveSelector=\"%@\";"
                        "var editableSelector=\"%@\";"
                        "function resolveElement(root, px, py) {"
                            "if (!root || typeof root.elementFromPoint !== 'function') { return null; }"
                            "var element = root.elementFromPoint(px, py);"
                            "while (element) {"
                                "if (element.shadowRoot && typeof element.shadowRoot.elementFromPoint === 'function') {"
                                    "var shadowRect = element.getBoundingClientRect();"
                                    "var shadowElement = resolveElement(element.shadowRoot, px - shadowRect.left, py - shadowRect.top);"
                                    "if (shadowElement && shadowElement !== element) {"
                                        "element = shadowElement;"
                                        "continue;"
                                    "}"
                                "}"
                                "if (element.tagName === 'IFRAME') {"
                                    "try {"
                                        "var frameRect = element.getBoundingClientRect();"
                                        "var frameDocument = element.contentDocument;"
                                        "var frameX = px - frameRect.left - element.clientLeft;"
                                        "var frameY = py - frameRect.top - element.clientTop;"
                                        "var frameElement = resolveElement(frameDocument, frameX, frameY);"
                                        "if (frameElement) {"
                                            "if (frameElement.ownerDocument === frameDocument) {"
                                                "eventX = frameX; eventY = frameY;"
                                            "}"
                                            "element = frameElement;"
                                            "continue;"
                                        "}"
                                    "} catch (error) {}"
                                "}"
                                "return element;"
                            "}"
                            "return null;"
                        "}"
                        "function closestMatch(element, selector) {"
                            "while (element) {"
                                "if (element.matches && element.matches(selector)) { return element; }"
                                "element = element.parentElement;"
                            "}"
                            "return null;"
                        "}"
                        "var resolvedElement = resolveElement(document, x, y);"
                        "var interactiveElement = closestMatch(resolvedElement, interactiveSelector);"
                        "var editableElement = closestMatch(resolvedElement, editableSelector);"
                        "%@"
                        "})()",
                        point.x, point.y, webViewWidth,
                        kInteractiveElementSelector,
                        kEditableElementSelector,
                        body];
}

- (NSString *)evaluateResolvedElementJavaScriptAtPoint:(CGPoint)point
                                                webView:(BrowserWebView *)webView
                                                   body:(NSString *)body {
    if (webView == nil) {
        return @"";
    }

    CGPoint roundedPoint = CGPointMake(llround(point.x), llround(point.y));
    NSString *script = [self resolvedElementScriptAtPoint:roundedPoint webViewWidth:0 body:body];
    return [webView stringByEvaluatingJavaScriptFromString:script] ?: @"";
}

- (NSString *)evaluateEditableElementJavaScriptAtPoint:(CGPoint)point
                                                webView:(BrowserWebView *)webView
                                                   body:(NSString *)body {
    NSString *wrappedBody = [NSString stringWithFormat:
                             @"function browserIsEditableCandidate(element) {"
                                 "if (!element) { return false; }"
                                 "var tagName = element.tagName ? element.tagName.toLowerCase() : '';"
                                 "if (element.matches && element.matches(editableSelector)) { return true; }"
                                 "if (tagName === 'textarea' || tagName === 'select') { return true; }"
                                 "if (element.isContentEditable) { return true; }"
                                 "return false;"
                             "}"
                             "function browserEditableTarget() {"
                                 "var stored = window.__browserLastEditableElement;"
                                 "if (stored && stored.isConnected && browserIsEditableCandidate(stored)) { return stored; }"
                                 "var active = document.activeElement;"
                                 "if (active && browserIsEditableCandidate(active)) {"
                                     "window.__browserLastEditableElement = active;"
                                     "return active;"
                                 "}"
                                 "var candidate = editableElement || interactiveElement || resolvedElement;"
                                 "if (candidate && browserIsEditableCandidate(candidate)) {"
                                     "window.__browserLastEditableElement = candidate;"
                                     "return candidate;"
                                 "}"
                                 "if (candidate && candidate.closest) {"
                                     "var fallback = candidate.closest(editableSelector) || candidate.closest('textarea, select');"
                                     "if (fallback && browserIsEditableCandidate(fallback)) {"
                                         "window.__browserLastEditableElement = fallback;"
                                         "return fallback;"
                                     "}"
                                 "}"
                                 "return null;"
                             "}"
                             "%@",
                             body];
    return [self evaluateResolvedElementJavaScriptAtPoint:point webView:webView body:wrappedBody];
}

- (void)checkHoverAtWebViewPoint:(CGPoint)point
                       webView:(BrowserWebView *)webView
                    completion:(void (^)(BOOL interactive))completion {
    NSString *body = [kPointerEventScript stringByAppendingString:
        @"var previous = window.__browserHoveredElement;"
         "if (previous !== resolvedElement) {"
             "dispatchPointerEvent(previous, 'pointerout', 0, resolvedElement);"
             "dispatchPointerEvent(previous, 'mouseout', 0, resolvedElement);"
             "dispatchPointerEvent(resolvedElement, 'pointerover', 0, previous);"
             "dispatchPointerEvent(resolvedElement, 'mouseover', 0, previous);"
             "window.__browserHoveredElement = resolvedElement;"
         "}"
         "dispatchPointerEvent(resolvedElement, 'pointermove', 0);"
         "dispatchPointerEvent(resolvedElement, 'mousemove', 0);"
         "return interactiveElement ? 'true' : 'false';"];
    NSString *script = [self resolvedElementScriptAtPoint:point
                                            webViewWidth:CGRectGetWidth(webView.frame)
                                                    body:body];
    [webView evaluateJavaScript:script completion:^(NSString *result) {
        completion([result isEqualToString:@"true"]);
    }];
}

- (void)clickElementAtDOMPoint:(CGPoint)point webView:(BrowserWebView *)webView {
    NSString *body = [NSString stringWithFormat:@"%@%@%@", kPointerEventScript, kClickScript,
                      @"dispatchClick(resolvedElement, editableElement || interactiveElement || resolvedElement);"];
    [self evaluateResolvedElementJavaScriptAtPoint:point webView:webView body:body];
}

- (NSString *)javaScriptEscapedString:(NSString *)string {
    NSString *escapedString = string ?: @"";
    escapedString = [escapedString stringByReplacingOccurrencesOfString:@"\\" withString:@"\\\\"];
    escapedString = [escapedString stringByReplacingOccurrencesOfString:@"'" withString:@"\\'"];
    escapedString = [escapedString stringByReplacingOccurrencesOfString:@"\n" withString:@"\\n"];
    escapedString = [escapedString stringByReplacingOccurrencesOfString:@"\r" withString:@"\\r"];
    escapedString = [escapedString stringByReplacingOccurrencesOfString:@"\u2028" withString:@"\\u2028"];
    escapedString = [escapedString stringByReplacingOccurrencesOfString:@"\u2029" withString:@"\\u2029"];
    return escapedString;
}

- (NSDictionary *)videoInfoAtDOMPoint:(CGPoint)point
                               webView:(BrowserWebView *)webView {
    NSString *result = [self evaluateResolvedElementJavaScriptAtPoint:point
                                                               webView:webView
                                                                  body:@"function browserAbsoluteURL(url) {"
                                                                       "if (!url) { return ''; }"
                                                                       "try { return String(new URL(url, document.baseURI).toString()); } catch (error) { return String(url); }"
                                                                       "}"
                                                                       "function browserVideoContainsPoint(video) {"
                                                                           "if (!video || typeof video.getBoundingClientRect !== 'function') { return false; }"
                                                                           "var rect = video.getBoundingClientRect();"
                                                                           "return x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;"
                                                                       "}"
                                                                       "function browserResolveVideoElement() {"
                                                                           "var candidate = resolvedElement;"
                                                                           "while (candidate) {"
                                                                               "if (candidate.tagName && candidate.tagName.toLowerCase() === 'video') { return candidate; }"
                                                                               "candidate = candidate.parentElement;"
                                                                           "}"
                                                                           "var videos = document.querySelectorAll('video');"
                                                                           "var bestVisibleVideo = null;"
                                                                           "var bestVisibleArea = 0;"
                                                                           "for (var i = 0; i < videos.length; i++) {"
                                                                               "var video = videos[i];"
                                                                               "if (browserVideoContainsPoint(video)) { return video; }"
                                                                               "if (!video || typeof video.getBoundingClientRect !== 'function') { continue; }"
                                                                               "var rect = video.getBoundingClientRect();"
                                                                               "var visibleWidth = Math.max(0, Math.min(rect.right, window.innerWidth) - Math.max(rect.left, 0));"
                                                                               "var visibleHeight = Math.max(0, Math.min(rect.bottom, window.innerHeight) - Math.max(rect.top, 0));"
                                                                               "var visibleArea = visibleWidth * visibleHeight;"
                                                                               "if (visibleArea <= 0) { continue; }"
                                                                               "if (!video.paused && !video.ended && video.readyState >= 2) { return video; }"
                                                                               "if (visibleArea > bestVisibleArea) {"
                                                                                   "bestVisibleArea = visibleArea;"
                                                                                   "bestVisibleVideo = video;"
                                                                               "}"
                                                                           "}"
                                                                           "return bestVisibleVideo;"
                                                                       "}"
                                                                       "function browserResolvePrimarySource(video) {"
                                                                           "if (!video) { return ''; }"
                                                                           "if (video.currentSrc) { return browserAbsoluteURL(video.currentSrc); }"
                                                                           "if (video.src) { return browserAbsoluteURL(video.src); }"
                                                                           "var sources = video.querySelectorAll('source');"
                                                                           "for (var i = 0; i < sources.length; i++) {"
                                                                               "var sourceSrc = sources[i].src || sources[i].getAttribute('src') || '';"
                                                                               "if (sourceSrc) { return browserAbsoluteURL(sourceSrc); }"
                                                                           "}"
                                                                           "return '';"
                                                                       "}"
                                                                       "function browserResolveSourceList(video) {"
                                                                           "var values = [];"
                                                                           "if (!video) { return values; }"
                                                                           "if (video.currentSrc) { values.push(browserAbsoluteURL(video.currentSrc)); }"
                                                                           "if (video.src && values.indexOf(browserAbsoluteURL(video.src)) === -1) { values.push(browserAbsoluteURL(video.src)); }"
                                                                           "var sources = video.querySelectorAll('source');"
                                                                           "for (var i = 0; i < sources.length; i++) {"
                                                                               "var sourceSrc = sources[i].src || sources[i].getAttribute('src') || '';"
                                                                               "sourceSrc = browserAbsoluteURL(sourceSrc);"
                                                                               "if (sourceSrc && values.indexOf(sourceSrc) === -1) { values.push(sourceSrc); }"
                                                                           "}"
                                                                           "return values;"
                                                                       "}"
                                                                       "var video = browserResolveVideoElement();"
                                                                       "if (!video) { return ''; }"
                                                                       "return JSON.stringify({"
                                                                           "src: browserResolvePrimarySource(video),"
                                                                           "sources: browserResolveSourceList(video),"
                                                                           "poster: browserAbsoluteURL(video.poster || ''),"
                                                                           "title: video.getAttribute('title') || video.getAttribute('aria-label') || document.title || '',"
                                                                           "tagName: video.tagName ? video.tagName.toLowerCase() : '',"
                                                                           "paused: !!video.paused"
                                                                       "});"];
    return [self JSONObjectFromJavaScriptString:result];
}

- (NSDictionary *)linkInfoAtDOMPoint:(CGPoint)point
                              webView:(BrowserWebView *)webView {
    NSString *result = [self evaluateResolvedElementJavaScriptAtPoint:point
                                                               webView:webView
                                                                  body:@"function browserAbsoluteURL(url) {"
                                                                       "if (!url) { return ''; }"
                                                                       "try { return String(new URL(url, document.baseURI).toString()); } catch (error) { return String(url); }"
                                                                       "}"
                                                                       "var element = interactiveElement || resolvedElement;"
                                                                       "if (!element) { return ''; }"
                                                                       "var link = null;"
                                                                       "if (element.closest) {"
                                                                           "link = element.closest('a[href]');"
                                                                       "}"
                                                                       "if (!link && element.tagName && element.tagName.toLowerCase() === 'a') {"
                                                                           "link = element;"
                                                                       "}"
                                                                       "if (!link) { return ''; }"
                                                                       "var href = link.href || (link.getAttribute ? (link.getAttribute('href') || '') : '');"
                                                                       "if (!href) { return ''; }"
                                                                       "var target = link.getAttribute ? (link.getAttribute('target') || '') : '';"
                                                                       "return JSON.stringify({"
                                                                           "href: browserAbsoluteURL(href),"
                                                                           "target: String(target || '').toLowerCase()"
                                                                       "});"];
    return [self JSONObjectFromJavaScriptString:result];
}

- (NSDictionary *)directVideoInfoAtDOMPoint:(CGPoint)point
                                     webView:(BrowserWebView *)webView {
    NSString *result = [self evaluateResolvedElementJavaScriptAtPoint:point
                                                               webView:webView
                                                                  body:@"function browserAbsoluteURL(url) {"
                                                                       "if (!url) { return ''; }"
                                                                       "try { return String(new URL(url, document.baseURI).toString()); } catch (error) { return String(url); }"
                                                                       "}"
                                                                       "function browserVideoContainsPoint(video) {"
                                                                           "if (!video || typeof video.getBoundingClientRect !== 'function') { return false; }"
                                                                           "var rect = video.getBoundingClientRect();"
                                                                           "return x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;"
                                                                       "}"
                                                                       "function browserResolveDirectVideoElement() {"
                                                                           "var candidate = resolvedElement;"
                                                                           "while (candidate) {"
                                                                               "if (candidate.tagName && candidate.tagName.toLowerCase() === 'video') { return candidate; }"
                                                                               "candidate = candidate.parentElement;"
                                                                           "}"
                                                                           "var videos = document.querySelectorAll('video');"
                                                                           "for (var i = 0; i < videos.length; i++) {"
                                                                               "if (browserVideoContainsPoint(videos[i])) { return videos[i]; }"
                                                                           "}"
                                                                           "return null;"
                                                                       "}"
                                                                       "function browserResolvePrimarySource(video) {"
                                                                           "if (!video) { return ''; }"
                                                                           "if (video.currentSrc) { return browserAbsoluteURL(video.currentSrc); }"
                                                                           "if (video.src) { return browserAbsoluteURL(video.src); }"
                                                                           "var sources = video.querySelectorAll('source');"
                                                                           "for (var i = 0; i < sources.length; i++) {"
                                                                               "var sourceSrc = sources[i].src || sources[i].getAttribute('src') || '';"
                                                                               "if (sourceSrc) { return browserAbsoluteURL(sourceSrc); }"
                                                                           "}"
                                                                           "return '';"
                                                                       "}"
                                                                       "function browserResolveSourceList(video) {"
                                                                           "var values = [];"
                                                                           "if (!video) { return values; }"
                                                                           "if (video.currentSrc) { values.push(browserAbsoluteURL(video.currentSrc)); }"
                                                                           "if (video.src && values.indexOf(browserAbsoluteURL(video.src)) === -1) { values.push(browserAbsoluteURL(video.src)); }"
                                                                           "var sources = video.querySelectorAll('source');"
                                                                           "for (var i = 0; i < sources.length; i++) {"
                                                                               "var sourceSrc = sources[i].src || sources[i].getAttribute('src') || '';"
                                                                               "sourceSrc = browserAbsoluteURL(sourceSrc);"
                                                                               "if (sourceSrc && values.indexOf(sourceSrc) === -1) { values.push(sourceSrc); }"
                                                                           "}"
                                                                           "return values;"
                                                                       "}"
                                                                       "var video = browserResolveDirectVideoElement();"
                                                                       "if (!video) { return ''; }"
                                                                       "return JSON.stringify({"
                                                                           "src: browserResolvePrimarySource(video),"
                                                                           "sources: browserResolveSourceList(video),"
                                                                           "poster: browserAbsoluteURL(video.poster || ''),"
                                                                           "title: video.getAttribute('title') || video.getAttribute('aria-label') || document.title || '',"
                                                                           "tagName: video.tagName ? video.tagName.toLowerCase() : '',"
                                                                           "paused: !!video.paused"
                                                                       "});"];
    return [self JSONObjectFromJavaScriptString:result];
}

- (BOOL)isVideoActivationTargetAtDOMPoint:(CGPoint)point
                                   webView:(BrowserWebView *)webView {
    NSString *result = [self evaluateResolvedElementJavaScriptAtPoint:point
                                                               webView:webView
                                                                  body:@"function browserVideoContainsPoint(video) {"
                                                                       "if (!video || typeof video.getBoundingClientRect !== 'function') { return false; }"
                                                                       "var rect = video.getBoundingClientRect();"
                                                                       "return x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;"
                                                                       "}"
                                                                       "function browserLooksLikeDismissControl(element) {"
                                                                           "if (!element) { return false; }"
                                                                           "var tagName = element.tagName ? element.tagName.toLowerCase() : '';"
                                                                           "var role = element.getAttribute ? (element.getAttribute('role') || '').toLowerCase() : '';"
                                                                           "var isButtonLike = tagName === 'button' || tagName === 'a' || role === 'button' ||"
                                                                               "(typeof element.onclick === 'function') ||"
                                                                               "(typeof element.tabIndex === 'number' && element.tabIndex >= 0);"
                                                                           "if (!isButtonLike) { return false; }"
                                                                           "var text = (element.textContent || '').replace(/\\s+/g, ' ').trim();"
                                                                           "var shortText = text.length <= 3 ? text : '';"
                                                                           "var label = ["
                                                                               "element.id || '',"
                                                                               "element.className || '',"
                                                                               "element.getAttribute ? (element.getAttribute('aria-label') || '') : '',"
                                                                               "element.getAttribute ? (element.getAttribute('title') || '') : '',"
                                                                               "element.getAttribute ? (element.getAttribute('name') || '') : '',"
                                                                               "shortText"
                                                                           "].join(' ').toLowerCase();"
                                                                           "if (!label) { return false; }"
                                                                           "if ((/(^|[^a-z])(close|dismiss|cancel|collapse|minimi[sz]e|exit)([^a-z]|$)/).test(label) ||"
                                                                               "label.indexOf('modal-close') !== -1 ||"
                                                                               "label.indexOf('icon-close') !== -1) {"
                                                                               "return true;"
                                                                           "}"
                                                                           "if (shortText === '×' || shortText === '✕' || shortText === '✖' || shortText === 'x' || shortText === 'X') {"
                                                                               "return true;"
                                                                           "}"
                                                                           "return false;"
                                                                       "}"
                                                                       "function browserMatchesVideoIntent(element) {"
                                                                           "if (!element) { return false; }"
                                                                           "if (browserLooksLikeDismissControl(element)) { return false; }"
                                                                           "var value = ["
                                                                               "element.id || '',"
                                                                               "element.className || '',"
                                                                               "element.getAttribute ? (element.getAttribute('role') || '') : '',"
                                                                               "element.getAttribute ? (element.getAttribute('aria-label') || '') : '',"
                                                                               "element.getAttribute ? (element.getAttribute('aria-description') || '') : '',"
                                                                               "element.getAttribute ? (element.getAttribute('title') || '') : ''"
                                                                           "].join(' ').toLowerCase();"
                                                                           "if (!value) { return false; }"
                                                                           "var hasPlayWord = (/(^|[^a-z])(play|watch|resume|trailer)([^a-z]|$)/).test(value);"
                                                                           "var hasControlWord = value.indexOf('ytp-') !== -1 || value.indexOf('video-play') !== -1 || value.indexOf('play-button') !== -1;"
                                                                           "return hasPlayWord || hasControlWord;"
                                                                       "}"
                                                                       "function browserContainsVideoAncestor(element) {"
                                                                           "var candidate = element;"
                                                                           "var depth = 0;"
                                                                           "while (candidate && depth < 10) {"
                                                                               "if (candidate.tagName && candidate.tagName.toLowerCase() === 'video') { return true; }"
                                                                               "candidate = candidate.parentElement;"
                                                                               "depth += 1;"
                                                                           "}"
                                                                           "return false;"
                                                                       "}"
                                                                       "function browserLooksLikeNavigationTarget(element) {"
                                                                           "if (!element) { return false; }"
                                                                           "var tagName = element.tagName ? element.tagName.toLowerCase() : '';"
                                                                           "if (tagName !== 'a' && tagName !== 'button') { return false; }"
                                                                           "if (element.closest && element.closest('nav, header, [role=\"navigation\"], .ac-gn, .ac-gn-content, .ac-gn-list, .globalnav')) { return true; }"
                                                                           "if (tagName === 'a') {"
                                                                               "var href = (element.getAttribute ? (element.getAttribute('href') || '') : '').trim().toLowerCase();"
                                                                               "if (href && href !== '#' && href.indexOf('javascript:') !== 0 && href.indexOf('mailto:') !== 0 && href.indexOf('tel:') !== 0) {"
                                                                                   "return true;"
                                                                               "}"
                                                                           "}"
                                                                           "return false;"
                                                                       "}"
                                                                       "if (browserLooksLikeNavigationTarget(interactiveElement) &&"
                                                                           "!browserContainsVideoAncestor(interactiveElement) &&"
                                                                           "!browserMatchesVideoIntent(interactiveElement)) {"
                                                                           "return 'false';"
                                                                       "}"
                                                                       "var candidate = resolvedElement;"
                                                                       "var candidateDepth = 0;"
                                                                       "while (candidate && candidateDepth < 10) {"
                                                                           "if (browserLooksLikeDismissControl(candidate)) { return 'false'; }"
                                                                           "if (candidate.tagName && candidate.tagName.toLowerCase() === 'video') { return 'true'; }"
                                                                           "if (browserMatchesVideoIntent(candidate)) { return 'true'; }"
                                                                           "candidate = candidate.parentElement;"
                                                                           "candidateDepth += 1;"
                                                                       "}"
                                                                       "var videos = document.querySelectorAll('video');"
                                                                       "for (var i = 0; i < videos.length; i++) {"
                                                                           "if (browserVideoContainsPoint(videos[i])) {"
                                                                               "if (browserLooksLikeNavigationTarget(interactiveElement) && !browserContainsVideoAncestor(interactiveElement)) { return 'false'; }"
                                                                               "if (browserLooksLikeDismissControl(interactiveElement) || browserLooksLikeDismissControl(resolvedElement)) { return 'false'; }"
                                                                               "return 'true';"
                                                                           "}"
                                                                       "}"
                                                                       "return 'false';"];
    return [result isEqualToString:@"true"];
}

- (BOOL)isVideoDismissTargetAtDOMPoint:(CGPoint)point
                                webView:(BrowserWebView *)webView {
    NSString *result = [self evaluateResolvedElementJavaScriptAtPoint:point
                                                               webView:webView
                                                                  body:@"function browserLooksLikeDismissControl(element) {"
                                                                       "if (!element) { return false; }"
                                                                       "var tagName = element.tagName ? element.tagName.toLowerCase() : '';"
                                                                       "var role = element.getAttribute ? (element.getAttribute('role') || '').toLowerCase() : '';"
                                                                       "var isButtonLike = tagName === 'button' || tagName === 'a' || role === 'button' ||"
                                                                           "(typeof element.onclick === 'function') ||"
                                                                           "(typeof element.tabIndex === 'number' && element.tabIndex >= 0);"
                                                                       "if (!isButtonLike) { return false; }"
                                                                       "var text = (element.textContent || '').replace(/\\s+/g, ' ').trim();"
                                                                       "var shortText = text.length <= 3 ? text : '';"
                                                                       "var label = ["
                                                                           "element.id || '',"
                                                                           "element.className || '',"
                                                                           "element.getAttribute ? (element.getAttribute('aria-label') || '') : '',"
                                                                           "element.getAttribute ? (element.getAttribute('title') || '') : '',"
                                                                           "element.getAttribute ? (element.getAttribute('name') || '') : '',"
                                                                           "shortText"
                                                                       "].join(' ').toLowerCase();"
                                                                       "if (!label) { return false; }"
                                                                       "if ((/(^|[^a-z])(close|dismiss|cancel|collapse|minimi[sz]e|exit)([^a-z]|$)/).test(label) ||"
                                                                           "label.indexOf('modal-close') !== -1 ||"
                                                                           "label.indexOf('icon-close') !== -1) {"
                                                                           "return true;"
                                                                       "}"
                                                                       "if (shortText === '×' || shortText === '✕' || shortText === '✖' || shortText === 'x' || shortText === 'X') {"
                                                                           "return true;"
                                                                       "}"
                                                                       "return false;"
                                                                   "}"
                                                                   "var candidate = interactiveElement || resolvedElement;"
                                                                   "while (candidate) {"
                                                                       "if (browserLooksLikeDismissControl(candidate)) { return 'true'; }"
                                                                       "candidate = candidate.parentElement;"
                                                                   "}"
                                                                   "return 'false';"];
    return [result isEqualToString:@"true"];
}

- (NSDictionary *)primedVideoInfoAtDOMPoint:(CGPoint)point
                                     webView:(BrowserWebView *)webView {
    [self evaluateResolvedElementJavaScriptAtPoint:point
                                           webView:webView
                                              body:@"window.__browserPrimedVideoInfo = '';"
                                                   "function browserAbsoluteURL(url) {"
                                                       "if (!url) { return ''; }"
                                                       "try { return String(new URL(url, document.baseURI).toString()); } catch (error) { return String(url); }"
                                                   "}"
                                                   "function browserVideoContainsPoint(video) {"
                                                       "if (!video || typeof video.getBoundingClientRect !== 'function') { return false; }"
                                                       "var rect = video.getBoundingClientRect();"
                                                       "return x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;"
                                                   "}"
                                                   "function browserResolveVideoElement() {"
                                                       "var candidate = resolvedElement;"
                                                       "while (candidate) {"
                                                           "if (candidate.tagName && candidate.tagName.toLowerCase() === 'video') { return candidate; }"
                                                           "candidate = candidate.parentElement;"
                                                       "}"
                                                       "var videos = document.querySelectorAll('video');"
                                                       "var bestVisibleVideo = null;"
                                                       "var bestVisibleArea = 0;"
                                                       "for (var i = 0; i < videos.length; i++) {"
                                                           "var video = videos[i];"
                                                           "if (browserVideoContainsPoint(video)) { return video; }"
                                                           "if (!video || typeof video.getBoundingClientRect !== 'function') { continue; }"
                                                           "var rect = video.getBoundingClientRect();"
                                                           "var visibleWidth = Math.max(0, Math.min(rect.right, window.innerWidth) - Math.max(rect.left, 0));"
                                                           "var visibleHeight = Math.max(0, Math.min(rect.bottom, window.innerHeight) - Math.max(rect.top, 0));"
                                                           "var visibleArea = visibleWidth * visibleHeight;"
                                                           "if (visibleArea <= 0) { continue; }"
                                                           "if (!video.paused && !video.ended && video.readyState >= 2) { return video; }"
                                                           "if (visibleArea > bestVisibleArea) {"
                                                               "bestVisibleArea = visibleArea;"
                                                               "bestVisibleVideo = video;"
                                                           "}"
                                                       "}"
                                                       "return bestVisibleVideo;"
                                                   "}"
                                                   "function browserResolvePrimarySource(video) {"
                                                       "if (!video) { return ''; }"
                                                       "if (video.currentSrc) { return browserAbsoluteURL(video.currentSrc); }"
                                                       "if (video.src) { return browserAbsoluteURL(video.src); }"
                                                       "var sources = video.querySelectorAll('source');"
                                                       "for (var i = 0; i < sources.length; i++) {"
                                                           "var sourceSrc = sources[i].src || sources[i].getAttribute('src') || '';"
                                                           "if (sourceSrc) { return browserAbsoluteURL(sourceSrc); }"
                                                       "}"
                                                       "return '';"
                                                   "}"
                                                   "function browserResolveSourceList(video) {"
                                                       "var values = [];"
                                                       "if (!video) { return values; }"
                                                       "if (video.currentSrc) { values.push(browserAbsoluteURL(video.currentSrc)); }"
                                                       "if (video.src && values.indexOf(browserAbsoluteURL(video.src)) === -1) { values.push(browserAbsoluteURL(video.src)); }"
                                                       "var sources = video.querySelectorAll('source');"
                                                       "for (var i = 0; i < sources.length; i++) {"
                                                           "var sourceSrc = sources[i].src || sources[i].getAttribute('src') || '';"
                                                           "sourceSrc = browserAbsoluteURL(sourceSrc);"
                                                           "if (sourceSrc && values.indexOf(sourceSrc) === -1) { values.push(sourceSrc); }"
                                                       "}"
                                                       "return values;"
                                                   "}"
                                                   "function browserStoreVideoInfo(video) {"
                                                       "if (!video) { return; }"
                                                       "window.__browserPrimedVideoInfo = JSON.stringify({"
                                                           "src: browserResolvePrimarySource(video),"
                                                           "sources: browserResolveSourceList(video),"
                                                           "poster: browserAbsoluteURL(video.poster || ''),"
                                                           "title: video.getAttribute('title') || video.getAttribute('aria-label') || document.title || '',"
                                                           "tagName: video.tagName ? video.tagName.toLowerCase() : '',"
                                                           "paused: !!video.paused"
                                                       "});"
                                                   "}"
                                                   "var video = browserResolveVideoElement();"
                                                   "if (!video) { return 'no-video'; }"
                                                   "try { if (video.focus) { video.focus(); } } catch (error) {}"
                                                   "var finish = function() {"
                                                       "try { if (video.pause) { video.pause(); } } catch (error) {}"
                                                       "browserStoreVideoInfo(video);"
                                                   "};"
                                                   "try {"
                                                       "var playResult = video.play ? video.play() : null;"
                                                       "if (playResult && typeof playResult.then === 'function') {"
                                                           "playResult.then(function() { setTimeout(finish, 0); }).catch(function() { setTimeout(finish, 0); });"
                                                       "} else {"
                                                           "setTimeout(finish, 0);"
                                                       "}"
                                                   "} catch (error) {"
                                                       "setTimeout(finish, 0);"
                                                   "}"
                                                   "return 'started';"];

    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:0.75];
    while ([deadline timeIntervalSinceNow] > 0) {
        NSString *result = [webView stringByEvaluatingJavaScriptFromString:@"window.__browserPrimedVideoInfo || ''"];
        NSDictionary *videoInfo = [self JSONObjectFromJavaScriptString:result];
        if (videoInfo.count > 0) {
            return videoInfo;
        }
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
    }

    return nil;
}

- (NSDictionary *)activateVideoTargetAtDOMPoint:(CGPoint)point
                                         webView:(BrowserWebView *)webView
                                         timeout:(NSTimeInterval)timeout {
    if (webView == nil) {
        return nil;
    }

    NSTimeInterval effectiveTimeout = timeout > 0.0 ? timeout : 1.5;
    NSString *activationScript = [NSString stringWithFormat:
                                  @"%@%@"
                                               "function browserMatchesVideoIntent(element) {"
                                                   "if (!element) { return false; }"
                                                   "if (browserLooksLikeDismissControl(element)) { return false; }"
                                                   "var value = ["
                                                       "element.id || '',"
                                                       "element.className || '',"
                                                       "element.getAttribute ? (element.getAttribute('role') || '') : '',"
                                                       "element.getAttribute ? (element.getAttribute('aria-label') || '') : '',"
                                                       "element.getAttribute ? (element.getAttribute('aria-description') || '') : '',"
                                                       "element.getAttribute ? (element.getAttribute('title') || '') : ''"
                                                   "].join(' ').toLowerCase();"
                                                   "if (!value) { return false; }"
                                                   "var hasPlayWord = (/(^|[^a-z])(play|watch|resume|trailer)([^a-z]|$)/).test(value);"
                                                   "var hasControlWord = value.indexOf('ytp-') !== -1 || value.indexOf('video-play') !== -1 || value.indexOf('play-button') !== -1;"
                                                   "return hasPlayWord || hasControlWord;"
                                               "}"
                                               "function browserLooksLikeDismissControl(element) {"
                                                   "if (!element) { return false; }"
                                                   "var tagName = element.tagName ? element.tagName.toLowerCase() : '';"
                                                   "var role = element.getAttribute ? (element.getAttribute('role') || '').toLowerCase() : '';"
                                                   "var isButtonLike = tagName === 'button' || tagName === 'a' || role === 'button' ||"
                                                       "(typeof element.onclick === 'function') ||"
                                                       "(typeof element.tabIndex === 'number' && element.tabIndex >= 0);"
                                                   "if (!isButtonLike) { return false; }"
                                                   "var text = (element.textContent || '').replace(/\\s+/g, ' ').trim();"
                                                   "var shortText = text.length <= 3 ? text : '';"
                                                   "var label = ["
                                                       "element.id || '',"
                                                       "element.className || '',"
                                                       "element.getAttribute ? (element.getAttribute('aria-label') || '') : '',"
                                                       "element.getAttribute ? (element.getAttribute('title') || '') : '',"
                                                       "element.getAttribute ? (element.getAttribute('name') || '') : '',"
                                                       "shortText"
                                                   "].join(' ').toLowerCase();"
                                                   "if (!label) { return false; }"
                                                   "if ((/(^|[^a-z])(close|dismiss|cancel|collapse|minimi[sz]e|exit)([^a-z]|$)/).test(label) ||"
                                                       "label.indexOf('modal-close') !== -1 ||"
                                                       "label.indexOf('icon-close') !== -1) {"
                                                       "return true;"
                                                   "}"
                                                   "if (shortText === '×' || shortText === '✕' || shortText === '✖' || shortText === 'x' || shortText === 'X') {"
                                                       "return true;"
                                                   "}"
                                                   "return false;"
                                               "}"
                                               "function browserActivationTarget() {"
                                                   "function browserContainsVideoAncestor(element) {"
                                                       "var candidate = element;"
                                                       "var depth = 0;"
                                                       "while (candidate && depth < 10) {"
                                                           "if (candidate.tagName && candidate.tagName.toLowerCase() === 'video') { return true; }"
                                                           "candidate = candidate.parentElement;"
                                                           "depth += 1;"
                                                       "}"
                                                       "return false;"
                                                   "}"
                                                   "function browserLooksLikeNavigationTarget(element) {"
                                                       "if (!element) { return false; }"
                                                       "var tagName = element.tagName ? element.tagName.toLowerCase() : '';"
                                                       "if (tagName !== 'a' && tagName !== 'button') { return false; }"
                                                       "if (element.closest && element.closest('nav, header, [role=\"navigation\"], .ac-gn, .ac-gn-content, .ac-gn-list, .globalnav')) { return true; }"
                                                       "if (tagName === 'a') {"
                                                           "var href = (element.getAttribute ? (element.getAttribute('href') || '') : '').trim().toLowerCase();"
                                                           "if (href && href !== '#' && href.indexOf('javascript:') !== 0 && href.indexOf('mailto:') !== 0 && href.indexOf('tel:') !== 0) {"
                                                               "return true;"
                                                           "}"
                                                       "}"
                                                       "return false;"
                                                   "}"
                                                   "var candidate = interactiveElement || resolvedElement;"
                                                   "if (browserLooksLikeNavigationTarget(candidate) &&"
                                                       "!browserContainsVideoAncestor(candidate) &&"
                                                       "!browserMatchesVideoIntent(candidate)) {"
                                                       "return null;"
                                                   "}"
                                                   "var depth = 0;"
                                                   "while (candidate && depth < 10) {"
                                                       "if (browserLooksLikeDismissControl(candidate)) { return null; }"
                                                       "if (candidate.tagName && candidate.tagName.toLowerCase() === 'video') { return candidate; }"
                                                       "if (browserMatchesVideoIntent(candidate)) { return candidate; }"
                                                       "candidate = candidate.parentElement;"
                                                       "depth += 1;"
                                                   "}"
                                                   "return interactiveElement || resolvedElement || null;"
                                               "}"
                                               "var target = browserActivationTarget();"
                                               "if (!target) { return 'no-target'; }"
                                               "dispatchClick(target, target);"
                                               "return 'clicked';", kPointerEventScript, kClickScript];
    [self evaluateResolvedElementJavaScriptAtPoint:point webView:webView body:activationScript];

    NSDictionary *lastVideoInfo = nil;
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:effectiveTimeout];
    while ([deadline timeIntervalSinceNow] > 0) {
        NSDictionary *directVideoInfo = [self directVideoInfoAtDOMPoint:point webView:webView];
        NSString *directSrc = [directVideoInfo[@"src"] isKindOfClass:[NSString class]] ? directVideoInfo[@"src"] : @"";
        NSArray *directSources = [directVideoInfo[@"sources"] isKindOfClass:[NSArray class]] ? directVideoInfo[@"sources"] : @[];
        if (directSrc.length > 0 || directSources.count > 0) {
            return directVideoInfo;
        }

        NSDictionary *videoInfo = [self videoInfoAtDOMPoint:point webView:webView];
        if (videoInfo.count > 0) {
            lastVideoInfo = videoInfo;
            NSString *videoSrc = [videoInfo[@"src"] isKindOfClass:[NSString class]] ? videoInfo[@"src"] : @"";
            NSArray *videoSources = [videoInfo[@"sources"] isKindOfClass:[NSArray class]] ? videoInfo[@"sources"] : @[];
            if (videoSrc.length > 0 || videoSources.count > 0) {
                return videoInfo;
            }
        }

        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }

    return lastVideoInfo;
}

- (NSArray<NSDictionary *> *)subtitleTracksInWebView:(BrowserWebView *)webView {
    NSString *result = [webView stringByEvaluatingJavaScriptFromString:
        @"(function() {"
            "var tracks = [];"
            "function add(src, label, language, active) {"
                "try { src = new URL(src, document.baseURI).href; } catch (error) { return; }"
                "if (!/^https?:/i.test(src) || tracks.some(function(track) { return track.src === src; })) { return; }"
                "label = String(label || '');"
                "language = String(language || (/^[a-z]{2,3}(-[a-z0-9]+)*$/i.test(label) ? label : ''));"
                "tracks.push({ src: src, label: label, language: language, active: !!active });"
            "}"
            "var video = Array.prototype.slice.call(document.querySelectorAll('video')).sort(function(a, b) {"
                "return b.offsetWidth * b.offsetHeight - a.offsetWidth * a.offsetHeight;"
            "})[0];"
            "if (!video) { return JSON.stringify({ tracks: tracks }); }"
            "Array.prototype.forEach.call(video.querySelectorAll('track'), function(element) {"
                "if (!/^(subtitles|captions)$/.test(element.kind) || !element.src) { return; }"
                "add(element.src, element.label, element.srclang, element.track && element.track.mode === 'showing');"
            "});"
            // JW Player keeps its subtitle files in its own playlist instead of <track> elements.
            "try {"
                "var container = video.closest('.jwplayer');"
                "var player = container && window.jwplayer ? window.jwplayer(container.id) : null;"
                "var files = player ? (player.getPlaylistItem().tracks || []).filter(function(track) { return !track.kind || /^(subtitles|captions)$/.test(track.kind); }) : [];"
                "var selected = player ? (player.getCaptionsList()[player.getCurrentCaptions()] || {}) : {};"
                "files.forEach(function(track) { add(track.file, track.label, track.language, selected.id !== 'off' && selected.label === track.label); });"
            "} catch (error) {}"
            "return JSON.stringify({ tracks: tracks });"
        "})();"];
    // The page can change what the script returns, so check every value again here.
    NSDictionary *response = [self JSONObjectFromJavaScriptString:result];
    NSArray *candidates = [response isKindOfClass:[NSDictionary class]] ? response[@"tracks"] : nil;
    NSMutableArray<NSDictionary *> *tracks = [NSMutableArray array];
    if (![candidates isKindOfClass:[NSArray class]]) {
        return tracks;
    }
    for (NSDictionary *candidate in candidates) {
        if (![candidate isKindOfClass:[NSDictionary class]] || ![candidate[@"src"] isKindOfClass:[NSString class]]) {
            continue;
        }
        NSString *scheme = [NSURL URLWithString:candidate[@"src"]].scheme.lowercaseString;
        if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) {
            continue;
        }
        NSString *label = [candidate[@"label"] isKindOfClass:[NSString class]] ? candidate[@"label"] : @"";
        NSString *language = [candidate[@"language"] isKindOfClass:[NSString class]] ? candidate[@"language"] : @"";
        BOOL active = [candidate[@"active"] isKindOfClass:[NSNumber class]] && [candidate[@"active"] boolValue];
        [tracks addObject:@{ @"src": candidate[@"src"], @"label": label, @"language": language, @"active": @(active) }];
        if (tracks.count == 100) {
            break;
        }
    }
    return tracks;
}

- (NSDictionary *)JSONObjectFromJavaScriptString:(NSString *)string {
    if (string.length == 0) {
        return nil;
    }

    NSData *data = [string dataUsingEncoding:NSUTF8StringEncoding];
    if (data == nil) {
        return nil;
    }

    id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    if (![object isKindOfClass:[NSDictionary class]]) {
        return nil;
    }

    return object;
}

@end
