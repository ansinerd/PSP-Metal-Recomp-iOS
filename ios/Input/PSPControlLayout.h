#import <UIKit/UIKit.h>

@interface PSPControlLayout : NSObject

@property(nonatomic) CGFloat opacity;
@property(nonatomic) BOOL temporarilyHidden;
@property(nonatomic, readonly) BOOL editing;
@property(nonatomic, copy) void (^onEndEditing)(void);

- (instancetype)initWithHost:(UIView *)host;
- (void)registerControl:(UIView *)view identifier:(NSString *)identifier;
- (void)setBaseSize:(CGSize)size forIdentifier:(NSString *)identifier;
- (void)setHidden:(BOOL)hidden forIdentifier:(NSString *)identifier;
- (BOOL)isHiddenForIdentifier:(NSString *)identifier;
- (NSArray<NSString *> *)registeredIdentifiers;
- (void)applyLayout;
- (void)beginEditing;
- (void)endEditing;
- (void)resetLayout;

@end
