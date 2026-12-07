#import "RDBaseListController.h"

#import "RDShared.h"

@implementation RDBaseListController

+ (NSMutableDictionary *)rdSettings {
    NSDictionary *onDisk = [NSDictionary dictionaryWithContentsOfFile:RDPlistPath];
    return onDisk ? [onDisk mutableCopy] : [NSMutableDictionary dictionary];
}

+ (void)rdSetValue:(id)value forKey:(NSString *)key {
    if (!key.length) return;
    // Read-modify-write a single key. Constructing a fresh dict here would wipe the
    // other switches whenever one is changed.
    NSMutableDictionary *settings = [self rdSettings];
    if (value) {
        [settings setObject:value forKey:key];
    } else {
        [settings removeObjectForKey:key];
    }
    [settings writeToFile:RDPlistPath atomically:YES];
    RDPostSettingsChanged();
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSDictionary *settings = [NSDictionary dictionaryWithContentsOfFile:RDPlistPath];
    id value = settings[specifier.properties[@"key"]];
    return value ?: specifier.properties[@"default"];
}

// 0.6.15: no [super setPreferenceValue:]. With a `defaults` domain on the
// specifier, super ALSO wrote the same plist through cfprefsd; cfprefsd later
// flushed its own cached copy over the file and dropped keys only this bundle
// writes directly (sliders, app list, card order). The file is now the single
// source of truth, and Root.plist no longer carries `defaults`.
- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    [[self class] rdSetValue:value forKey:specifier.properties[@"key"]];
}

@end
