//
//  openurl.m
//  ios_system
//
//  Created by Nicolas Holzschuch on 11/01/2019.
//  Copyright © 2019 Nicolas Holzschuch. All rights reserved.
//
#include <stdio.h>
#include "ios_system/ios_system.h"
#include "ios_error.h"

#import <UIKit/UIKit.h>

// Helper function to get key window compatible with iOS 13+ and visionOS
UIWindow *__get_key_window(void) {
    // Use window scene API for iOS 13+ and visionOS
    NSSet<UIScene *> *connectedScenes = [UIApplication sharedApplication].connectedScenes;
    for (UIScene *scene in connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.activationState == UISceneActivationStateForegroundActive) {
                // On iOS 15+, UIWindowScene has keyWindow property
                if (@available(iOS 15.0, *)) {
                    if (windowScene.keyWindow) {
                        return windowScene.keyWindow;
                    }
                }
                // For iOS 13-14, find the key window in the scene's windows
                for (UIWindow *window in windowScene.windows) {
                    if (window.isKeyWindow) {
                        return window;
                    }
                }
            }
        }
    }
    return nil;
}

NSArray<NSString *> *__known_browsers(void) {
  // TODO: @"opera" opera-http(s): doesn't work
  return @[@"googlechrome", @"firefox", @"safari", @"yandexbrowser", @"brave", @"opera"];
}

NSURL *__browser_app_url(NSURL *srcURL) {
  if (!srcURL) {
    return nil;
  }
  
  NSString *scheme = srcURL.scheme;
  BOOL isWebLink = [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
  if (!isWebLink) {
    return nil;
  }
  
  char *browserEnvVar = getenv("BROWSER");
  if (!browserEnvVar) {
    return nil;
  }

  NSString *browser = [@(browserEnvVar) lowercaseString];
  if (![__known_browsers() containsObject:browser]) {
    return nil;
  }
  
  if ([browser isEqualToString:@"safari"]) {
    return nil;
  }
  
  NSString *absSrcURLStr = [srcURL absoluteString];
  
  // browsers with the open-url scheme:
  if (([browser isEqualToString:@"firefox"]) ||
      ([browser isEqualToString:@"brave"]) ||
      ([browser isEqualToString:@"opera"])) {
    NSString *url = [absSrcURLStr
                        stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    NSString *openUrl = [@"://open-url?url=" stringByAppendingString:url];
    url = [browser stringByAppendingString:openUrl];
    return [NSURL URLWithString:url];
  }
  
  if ([browser isEqualToString:@"yandexbrowser"]) {
    NSString *url = [absSrcURLStr
                     stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
    url = [@"yandexbrowser-open-url://" stringByAppendingString:url];
    return [NSURL URLWithString:url];
  }
  
  // googlechrome: replace "http" with "googlechrome"
  NSString *browserAppUrlStr = [absSrcURLStr stringByReplacingCharactersInRange:NSMakeRange(0, 4) withString:browser];
  return [NSURL URLWithString:browserAppUrlStr];
}

// ------------------------------------------------------------------------------------------------
// The `openurl` command still available. The `open` command checks if the passed argument is a file path, if it is, it opens it with an `UIActivityViewController` and if not, it calls the `openurl` command.
// ------------------------------------------------------------------------------------------------

// MARK: - URL

int openurl_main(int argc, char *argv[]) {
  
  NSString *usage = [@[@"Usage: openurl url",
                       @"you can change default browser with BROWSER env var:",
                       [NSString stringWithFormat: @"  %@", [__known_browsers() componentsJoinedByString:@", "]],
                       ] componentsJoinedByString:@"\n"];
  
  if ((argc < 2) || (strcmp(argv[1], "-h") == 0) || (strcmp(argv[1], "--help") == 0)) {
    fprintf(thread_stdout, "%s\n", usage.UTF8String);
    return -1;
  }
  
  // URL could contain several lines. We keep only the first:
  NSString* urlString = [NSString stringWithCString:argv[1] encoding:NSUTF8StringEncoding];
  NSArray*  urlLines = [urlString componentsSeparatedByString:@"\n"];

  NSURL *locationURL = [NSURL URLWithString: urlLines[0]];
  if (!locationURL) {
    fprintf(thread_stderr, "%s\n", "Invalid URL");
    fprintf(thread_stderr, "%s\n", usage.UTF8String);
    return -1;
  }
  
#if TARGET_OS_VISION
  // UIApplication openURL is not available on visionOS
  // visionOS apps should use NSWorkspace or other appropriate APIs
  fprintf(thread_stderr, "openURL is not supported on visionOS\n");
  return 1;
#else
  dispatch_async(dispatch_get_main_queue(), ^{
    NSURL *browserAppURL = __browser_app_url(locationURL);
    [[UIApplication sharedApplication] openURL:browserAppURL ?: locationURL
                                       options:@{}
                             completionHandler:nil];
  });
  return 0;
#endif
}

// MARK: - File path

int open_main(int argc, char *argv[]) {
  NSString *usage = [@[@"Usage: open url|path",
                       @"you can change default browser with BROWSER env var:",
                       [NSString stringWithFormat: @"  %@", [__known_browsers() componentsJoinedByString:@", "]],
                       ] componentsJoinedByString:@"\n"];
  
  if ((argc < 2) || (strcmp(argv[1], "-h") == 0) || (strcmp(argv[1], "--help") == 0)) {
    fprintf(thread_stdout, "%s\n", usage.UTF8String);
    return -1;
  }
  
    NSURL *fileURL = [NSURL fileURLWithPath:@(argv[1]) relativeToURL:[NSURL fileURLWithPath:NSFileManager.defaultManager.currentDirectoryPath]];
  // NSURL *fileURL = [NSURL fileURLWithPath:[@(argv[1]) stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet] relativeToURL:[NSURL fileURLWithPath:NSFileManager.defaultManager.currentDirectoryPath]];
  
  if (fileURL && [NSFileManager.defaultManager fileExistsAtPath:fileURL.path]) {
    dispatch_async(dispatch_get_main_queue(), ^{

      UIWindow *window = __get_key_window();

      // The command has already returned, so its streams are gone. This
      // block runs on the main thread, where thread_stderr is NULL.
      if (!window) {
        NSLog(@"open: no foreground window to present from");
        return;
      }

      UIViewController *topController = window.rootViewController;
      
      while (topController.presentedViewController) {
        topController = topController.presentedViewController;
      }
      
      if (topController == NULL) {
        NSLog(@"open: no view controller to present from");
        return;
      }
      
      UIActivityViewController *activityViewController = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:NULL];
      activityViewController.excludedActivityTypes = @[@"com.apple.mobilenotes.SharingExtension"]; // Notes fails every time (and blocks the app).
      activityViewController.popoverPresentationController.sourceView = window;
      activityViewController.popoverPresentationController.sourceRect = CGRectZero;
      [topController presentViewController:activityViewController animated:YES completion:NULL];
    });
    return 0;
  }
  
  return openurl_main(argc, argv);
}

void display_alert(NSString* title, NSString* message) {
  dispatch_async(dispatch_get_main_queue(), ^{

    UIWindow *window = __get_key_window();

    if (!window) {
      return;
    }

    UIViewController *topController = window.rootViewController;
    
    while (topController.presentedViewController) {
      topController = topController.presentedViewController;
    }
    
    if (topController == NULL) {
      return;
    }
    
    UIAlertController* alert = [UIAlertController alertControllerWithTitle:title
                                   message:message
                                   preferredStyle:UIAlertControllerStyleAlert];
     
    UIAlertAction* defaultAction = [UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault
       handler:^(UIAlertAction * action) {}];
     
    [alert addAction:defaultAction];
    [topController presentViewController:alert animated:YES completion:nil];
  });
  return;
}
