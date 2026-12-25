//
//  AMUpdate.m
//  AppMaster
//
//  In-app "update available" tweak. It is injected into every app that is signed by
//  the AppMaster store, so the alert shows INSIDE the app when it is opened (and every
//  few minutes while the app stays open).
//
//  Flow (v35 - every subscriber signs with his OWN certificate, no server involved):
//    app opens -> read the store feed -> newer version of this bundle id? -> show the sheet
//    tap "Update now" -> appmaster://update/<bundle id> -> the store downloads the new IPA,
//    signs it with the subscriber's own certificate and opens the iOS install prompt;
//    same bundle id + same certificate = the app is updated in place.
//
//  The dashboard settings (app_settings row "update_alert": enabled / force /
//  allow_ignore / snooze_hours) are the same ones the store used before.
//

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>

#define AMU_FEED     @"https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/app-catalog-feed"
// v43: newest version of ONE app straight from the table (no cache). The feed above is cached for
// up to 5 minutes on the server, so it is only used as a fallback now.
#define AMU_LATEST   @"https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/app-latest"
// v70: the signing server signs the update and returns the iOS install link, without opening the store
#define AMU_UPDATE   @"https://sign.appmaster.app/api/update"
#define AMU_SCHEME   @"appmaster"
#define AMU_SETTINGS @"https://seemtaruyoixqdfdqwfv.supabase.co/rest/v1/app_settings?key=eq.update_alert&select=value"
#define AMU_ANON     @"sb_publishable_9_H2pUoJ1HTBhYnBR2bsRA_fR0L66s3"

#pragma mark - Helpers

static BOOL AMUArabic(void) {
	NSString *lang = [NSLocale preferredLanguages].firstObject;
	return [lang hasPrefix:@"ar"];
}

static NSString *AMUT(NSString *ar, NSString *en) {
	return AMUArabic() ? ar : en;
}

static NSString *AMUString(id value) {
	if ([value isKindOfClass:[NSString class]]) return value;
	if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value stringValue];
	return @"";
}

static BOOL AMUBool(id value, BOOL fallback) {
	if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
	if ([value isKindOfClass:[NSString class]]) {
		NSString *s = [(NSString *)value lowercaseString];
		if ([s isEqualToString:@"true"] || [s isEqualToString:@"1"]) return YES;
		if ([s isEqualToString:@"false"] || [s isEqualToString:@"0"]) return NO;
	}
	return fallback;
}

static double AMUNumber(id value, double fallback) {
	if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value doubleValue];
	if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) return [(NSString *)value doubleValue];
	return fallback;
}

static NSArray<NSNumber *> *AMUParts(NSString *version) {
	NSMutableArray<NSNumber *> *parts = [NSMutableArray array];
	NSCharacterSet *digits = [NSCharacterSet decimalDigitCharacterSet];
	NSScanner *scanner = [NSScanner scannerWithString:version];
	scanner.charactersToBeSkipped = [digits invertedSet];
	NSInteger value = 0;
	while (!scanner.isAtEnd) {
		if ([scanner scanInteger:&value]) [parts addObject:@(value)];
		else break;
	}
	return parts;
}

/// YES when `a` is a newer version than `b` (numeric, so 1.10 > 1.9)
static BOOL AMUIsNewer(NSString *a, NSString *b) {
	a = [a stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	b = [b stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if (!a.length) return NO;
	NSArray<NSNumber *> *pa = AMUParts(a);
	NSArray<NSNumber *> *pb = AMUParts(b);
	if (!pa.count || !pb.count) return ![a isEqualToString:b];
	NSUInteger count = MAX(pa.count, pb.count);
	for (NSUInteger i = 0; i < count; i++) {
		NSInteger m = i < pa.count ? pa[i].integerValue : 0;
		NSInteger n = i < pb.count ? pb[i].integerValue : 0;
		if (m != n) return m > n;
	}
	return NO;
}

static NSString *AMUCurrentVersion(void) {
	NSDictionary *info = [NSBundle mainBundle].infoDictionary;
	NSString *v = AMUString(info[@"CFBundleShortVersionString"]);
	if (!v.length) v = AMUString(info[@"CFBundleVersion"]);
	return v;
}

static NSString *AMUEncode(NSString *value) {
	NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:
		@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"];
	return [value stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: value;
}

/// AppMaster v60: what the store wrote into this app's Info.plist when it signed it
static NSString *AMUTag(NSString *key) {
	id value = [NSBundle mainBundle].infoDictionary[key];
	return [value isKindOfClass:[NSString class]] ? value : @"";
}

/// names compared without case, spaces and punctuation
static NSString *AMUNorm(NSString *value) {
	NSString *lower = [(value ?: @"") lowercaseString];
	NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"[^\\p{L}\\p{N}]+" options:0 error:nil];
	return [re stringByReplacingMatchesInString:lower options:0 range:NSMakeRange(0, lower.length) withTemplate:@""];
}

static void AMUGet(NSURL *url, NSDictionary<NSString *, NSString *> *headers, void (^done)(id json)) {
	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url
	                                                        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
	                                                    timeoutInterval:15];
	for (NSString *key in headers) [request setValue:headers[key] forHTTPHeaderField:key];

	NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithRequest:request
	    completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		id object = nil;
		NSInteger code = [response isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)response).statusCode : 0;
		if (data && !error && code == 200) {
			object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
		}
		dispatch_async(dispatch_get_main_queue(), ^{ done(object); });
	}];
	[task resume];
}

#pragma mark - The sheet

static UIColor *AMUAccent(void) {
	return [UIColor colorWithRed:0.45 green:0.38 blue:1.0 alpha:1.0];
}

static UIButton *AMUButton(NSString *title, UIColor *background, UIColor *foreground, CGFloat height, CGFloat fontSize) {
	UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
	[button setTitle:title forState:UIControlStateNormal];
	[button setTitleColor:foreground forState:UIControlStateNormal];
	button.titleLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];
	button.titleLabel.adjustsFontSizeToFitWidth = YES;
	button.titleLabel.minimumScaleFactor = 0.7;
	button.backgroundColor = background;
	button.layer.cornerRadius = height / 2.0;
	button.clipsToBounds = YES;
	button.translatesAutoresizingMaskIntoConstraints = NO;
	[button.heightAnchor constraintEqualToConstant:height].active = YES;
	return button;
}

/// iOS does not say which button was pressed on its install prompt, so the app never leaves by
/// itself: a second small question decides. "Close" keeps the app exactly as it is.
static void AMUAskAfterPrompt(void) {
	NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
	__block id resign = nil;
	__block id active = nil;
	resign = [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
		[center removeObserver:resign];
		active = [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
			[center removeObserver:active];
			UIWindowScene *scene = nil;
			for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
				if ([candidate isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene *)candidate; break; }
			}
			__block UIWindow *window = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
			window.windowLevel = UIWindowLevelAlert + 2000;
			window.rootViewController = [[UIViewController alloc] init];
			[window makeKeyAndVisible];

			UIAlertController *alert = [UIAlertController
				alertControllerWithTitle:AMUT(@"إكمال التحديث", @"Finish the update")
				message:AMUT(@"إذا ضغطت «تثبيت» اختر «إكمال التحديث» حتى يبدأ التثبيت.", @"If you tapped Install, choose Finish to start installing.")
				preferredStyle:UIAlertControllerStyleAlert];
			[alert addAction:[UIAlertAction actionWithTitle:AMUT(@"إغلاق", @"Close") style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
				window.hidden = YES;
				window = nil;
			}]];
			[alert addAction:[UIAlertAction actionWithTitle:AMUT(@"إكمال التحديث", @"Finish") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
				window.hidden = YES;
				window = nil;
				UIControl *control = [[UIControl alloc] init];
				[control sendAction:NSSelectorFromString(@"suspend") to:[UIApplication sharedApplication] forEvent:nil];
			}]];
			[window.rootViewController presentViewController:alert animated:YES completion:nil];
		}];
	}];
}

@interface AMUViewController : UIViewController
@property (nonatomic, copy) NSString *appName;
@property (nonatomic, copy) NSString *latestVersion;
@property (nonatomic, copy) NSString *currentVersion;
@property (nonatomic, copy) NSString *notes;
@property (nonatomic, copy) NSString *iconURL;
@property (nonatomic, copy) NSString *bundleId;
@property (nonatomic, copy) NSString *ipaVersion;
@property (nonatomic, assign) BOOL force;
@property (nonatomic, assign) BOOL allowIgnore;
@property (nonatomic, copy) void (^onLater)(void);
@property (nonatomic, copy) void (^onHide)(void);
@property (nonatomic, copy) void (^onFailed)(void);
@property (nonatomic, copy) void (^onIgnore)(void);
@property (nonatomic, copy) void (^onUpdateStarted)(void);
@end

@implementation AMUViewController {
	UIButton *_updateButton;
	UIButton *_laterButton;
	UIButton *_ignoreButton;
	UIStackView *_secondaryRow;
	UIStackView *_installingBox;
	UILabel *_statusLabel;
	UILabel *_hintLabel;
	BOOL _storeOnly;
	UIImageView *_iconView;
	BOOL _installing;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
	return UIStatusBarStyleLightContent;
}

- (void)viewDidLoad {
	[super viewDidLoad];

	BOOL rtl = AMUArabic();
	UISemanticContentAttribute semantic = rtl ? UISemanticContentAttributeForceRightToLeft : UISemanticContentAttributeForceLeftToRight;
	NSTextAlignment align = rtl ? NSTextAlignmentRight : NSTextAlignmentLeft;

	if (@available(iOS 13.0, *)) {
		self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
	}
	self.view.backgroundColor = [UIColor colorWithWhite:0.11 alpha:1.0];
	self.view.semanticContentAttribute = semantic;
	UILayoutGuide *safe = self.view.safeAreaLayoutGuide;

	// close (top left, like the RyukSign sheet)
	UIButton *close = AMUButton(AMUT(@"إغلاق", @"Close"), [UIColor colorWithWhite:1.0 alpha:0.14], [UIColor whiteColor], 34, 15);
	close.contentEdgeInsets = UIEdgeInsetsMake(0, 18, 0, 18);
	[close addTarget:self action:@selector(tapLater) forControlEvents:UIControlEventTouchUpInside];
	close.hidden = self.force;
	[self.view addSubview:close];

	UILabel *title = [[UILabel alloc] init];
	title.translatesAutoresizingMaskIntoConstraints = NO;
	title.text = AMUT(@"يتوفر تحديث", @"Update Available");
	title.font = [UIFont systemFontOfSize:30 weight:UIFontWeightBold];
	title.textColor = [UIColor whiteColor];
	title.textAlignment = align;
	[self.view addSubview:title];

	// app card
	_iconView = [[UIImageView alloc] init];
	_iconView.translatesAutoresizingMaskIntoConstraints = NO;
	_iconView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
	_iconView.layer.cornerRadius = 15;
	_iconView.clipsToBounds = YES;
	_iconView.contentMode = UIViewContentModeScaleAspectFill;
	[_iconView.widthAnchor constraintEqualToConstant:64].active = YES;
	[_iconView.heightAnchor constraintEqualToConstant:64].active = YES;

	UILabel *name = [[UILabel alloc] init];
	name.text = self.appName;
	name.font = [UIFont systemFontOfSize:20 weight:UIFontWeightSemibold];
	name.textColor = [UIColor whiteColor];
	name.textAlignment = align;
	name.numberOfLines = 2;

	UILabel *versions = [[UILabel alloc] init];
	versions.text = [NSString stringWithFormat:@"%@: %@\n%@: %@",
	                 AMUT(@"الإصدار الجديد", @"New version"), self.latestVersion,
	                 AMUT(@"الإصدار الحالي", @"Installed version"), self.currentVersion];
	versions.font = [UIFont systemFontOfSize:14];
	versions.textColor = [UIColor colorWithWhite:1.0 alpha:0.6];
	versions.textAlignment = align;
	versions.numberOfLines = 2;

	UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[name, versions]];
	texts.axis = UILayoutConstraintAxisVertical;
	texts.spacing = 4;
	texts.semanticContentAttribute = semantic;

	UIStackView *card = [[UIStackView alloc] initWithArrangedSubviews:@[_iconView, texts]];
	card.translatesAutoresizingMaskIntoConstraints = NO;
	card.axis = UILayoutConstraintAxisHorizontal;
	card.alignment = UIStackViewAlignmentCenter;
	card.spacing = 14;
	card.semanticContentAttribute = semantic;
	[self.view addSubview:card];

	UILabel *whatsNew = [[UILabel alloc] init];
	whatsNew.translatesAutoresizingMaskIntoConstraints = NO;
	whatsNew.text = AMUT(@"ما الجديد", @"What's new");
	whatsNew.font = [UIFont systemFontOfSize:19 weight:UIFontWeightBold];
	whatsNew.textColor = [UIColor whiteColor];
	whatsNew.textAlignment = align;
	[self.view addSubview:whatsNew];

	UITextView *notes = [[UITextView alloc] init];
	notes.translatesAutoresizingMaskIntoConstraints = NO;
	notes.editable = NO;
	notes.backgroundColor = [UIColor clearColor];
	notes.textColor = [UIColor colorWithWhite:1.0 alpha:0.62];
	notes.font = [UIFont systemFontOfSize:15];
	notes.textAlignment = align;
	notes.textContainerInset = UIEdgeInsetsZero;
	notes.textContainer.lineFragmentPadding = 0;
	notes.text = self.notes.length ? self.notes : AMUT(@"تحسينات وإصلاحات.", @"Improvements and bug fixes.");
	[self.view addSubview:notes];

	// buttons
	_updateButton = AMUButton(AMUT(@"التحديث الآن", @"Update Now"), AMUAccent(), [UIColor whiteColor], 54, 18);
	[_updateButton addTarget:self action:@selector(tapUpdate) forControlEvents:UIControlEventTouchUpInside];

	_laterButton = AMUButton(AMUT(@"ذكّرني لاحقاً", @"Remind Me Later"), [UIColor colorWithWhite:1.0 alpha:0.14], [UIColor whiteColor], 46, 15);
	[_laterButton addTarget:self action:@selector(tapLater) forControlEvents:UIControlEventTouchUpInside];

	_ignoreButton = AMUButton(AMUT(@"تجاهل هذا الإصدار", @"Skip This Version"), [UIColor colorWithWhite:1.0 alpha:0.14], [UIColor colorWithRed:1.0 green:0.35 blue:0.35 alpha:1.0], 46, 15);
	[_ignoreButton addTarget:self action:@selector(tapIgnore) forControlEvents:UIControlEventTouchUpInside];
	_ignoreButton.hidden = !self.allowIgnore;

	_secondaryRow = [[UIStackView alloc] initWithArrangedSubviews:@[_laterButton, _ignoreButton]];
	_secondaryRow.axis = UILayoutConstraintAxisHorizontal;
	_secondaryRow.distribution = UIStackViewDistributionFillEqually;
	_secondaryRow.spacing = 10;
	_secondaryRow.semanticContentAttribute = semantic;
	_secondaryRow.hidden = self.force;

	// shown while the iOS install prompt is open
	UIActivityIndicatorView *spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
	spinner.color = [UIColor whiteColor];
	[spinner startAnimating];
	UILabel *installing = [[UILabel alloc] init];
	installing.text = AMUT(@"جارٍ فتح المتجر…", @"Opening the store…");
	installing.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
	installing.textColor = [UIColor whiteColor];
	installing.textAlignment = NSTextAlignmentCenter;
	UILabel *hint = [[UILabel alloc] init];
	hint.text = AMUT(@"سيجهّز المتجر التحديث بشهادتك ثم تظهر نافذة التثبيت. اضغط «تثبيت» وسيتحدّث التطبيق في مكانه.",
	                 @"The store prepares the update with your certificate, then the install prompt appears. Tap Install and the app updates in place.");
	hint.font = [UIFont systemFontOfSize:13];
	hint.textColor = [UIColor colorWithWhite:1.0 alpha:0.5];
	hint.textAlignment = NSTextAlignmentCenter;
	hint.numberOfLines = 0;
	_installingBox = [[UIStackView alloc] initWithArrangedSubviews:@[spinner, installing, hint]];
	_installingBox.axis = UILayoutConstraintAxisVertical;
	_installingBox.alignment = UIStackViewAlignmentCenter;
	_installingBox.spacing = 10;
	_installingBox.hidden = YES;
	_statusLabel = installing;
	_hintLabel = hint;

	UIStackView *bottom = [[UIStackView alloc] initWithArrangedSubviews:@[_installingBox, _updateButton, _secondaryRow]];
	bottom.translatesAutoresizingMaskIntoConstraints = NO;
	bottom.axis = UILayoutConstraintAxisVertical;
	bottom.spacing = 12;
	[self.view addSubview:bottom];

	[NSLayoutConstraint activateConstraints:@[
		[close.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
		[close.leftAnchor constraintEqualToAnchor:safe.leftAnchor constant:16],

		[title.topAnchor constraintEqualToAnchor:close.bottomAnchor constant:18],
		[title.leftAnchor constraintEqualToAnchor:safe.leftAnchor constant:24],
		[title.rightAnchor constraintEqualToAnchor:safe.rightAnchor constant:-24],

		[card.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:24],
		[card.leftAnchor constraintEqualToAnchor:safe.leftAnchor constant:24],
		[card.rightAnchor constraintEqualToAnchor:safe.rightAnchor constant:-24],

		[whatsNew.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:26],
		[whatsNew.leftAnchor constraintEqualToAnchor:safe.leftAnchor constant:24],
		[whatsNew.rightAnchor constraintEqualToAnchor:safe.rightAnchor constant:-24],

		[notes.topAnchor constraintEqualToAnchor:whatsNew.bottomAnchor constant:8],
		[notes.leftAnchor constraintEqualToAnchor:safe.leftAnchor constant:24],
		[notes.rightAnchor constraintEqualToAnchor:safe.rightAnchor constant:-24],
		[notes.bottomAnchor constraintEqualToAnchor:bottom.topAnchor constant:-14],

		[bottom.leftAnchor constraintEqualToAnchor:safe.leftAnchor constant:24],
		[bottom.rightAnchor constraintEqualToAnchor:safe.rightAnchor constant:-24],
		[bottom.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
	]];

	[self loadIcon];
}

- (void)loadIcon {
	if (!self.iconURL.length) return;
	NSURL *url = [NSURL URLWithString:self.iconURL];
	if (!url) return;
	UIImageView *iconView = _iconView;
	NSURLSessionDataTask *task = [[NSURLSession sharedSession] dataTaskWithURL:url
	    completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		UIImage *image = data ? [UIImage imageWithData:data] : nil;
		if (!image) return;
		dispatch_async(dispatch_get_main_queue(), ^{ iconView.image = image; });
	}];
	[task resume];
}

- (void)setInstalling:(BOOL)installing {
	_installing = installing;
	_installingBox.hidden = !installing;
	_updateButton.hidden = installing;
	_secondaryRow.hidden = installing || self.force;
}

- (void)tapUpdate {
	if (_installing) return;
	[self setInstalling:YES];

	// signed by the server: needs the token written into this app when it was signed
	if (AMUTag(@"AMToken").length && !_storeOnly) {
		[self updateFromServer];
	} else {
		[self updateThroughStore];
	}
}

- (void)updateFromServer {
	// one line only, then the window closes and the app stays usable while the update is prepared
	for (UIView *view in _installingBox.arrangedSubviews) view.hidden = (view != _hintLabel);
	_hintLabel.text = AMUT(@"ستظهر نافذة التثبيت في الأعلى، اضغط على «تثبيت»",
	                       @"The install window will appear at the top, tap \"Install\"");
	_hintLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
	_hintLabel.textColor = [UIColor whiteColor];
	if (!self.force) {
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			if (self->_installing && self.onHide) self.onHide();
		});
	}

	NSDictionary *info = [NSBundle mainBundle].infoDictionary;
	NSString *display = AMUString(info[@"CFBundleDisplayName"]);
	if (!display.length) display = AMUString(info[@"CFBundleName"]);
	NSDictionary *body = @{ @"token": AMUTag(@"AMToken"),
	                        @"bundle": [NSBundle mainBundle].bundleIdentifier ?: @"",
	                        @"name": AMUTag(@"AMStoreName").length ? AMUTag(@"AMStoreName") : (self.appName ?: @""),
	                        @"ipa": AMUTag(@"AMStoreIPA"),
	                        @"display": display,
	                        @"icon": self.iconURL ?: @"" };

	NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:AMU_UPDATE]
	                                                        cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
	                                                    timeoutInterval:40];
	request.HTTPMethod = @"POST";
	[request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
	request.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];

	// kept alive on purpose: the window may already be closed when the answer arrives
	AMUViewController *strongSelf = self;
	NSURLSession *session = [NSURLSession sharedSession];
	request.timeoutInterval = 180;
	[[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
		id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
		NSString *link = [json isKindOfClass:[NSDictionary class]] ? AMUString(((NSDictionary *)json)[@"install_url"]) : @"";
		dispatch_async(dispatch_get_main_queue(), ^{
			if (![link hasPrefix:@"itms-services://"]) {
				[strongSelf serverFailed];
				return;
			}
			AMUAskAfterPrompt();
			[[UIApplication sharedApplication] openURL:[NSURL URLWithString:link] options:@{} completionHandler:^(BOOL success) {
				if (!success) { [strongSelf serverFailed]; return; }
				dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
					[strongSelf setInstalling:NO];
				});
			}];
		});
	}] resume];
}

/// the server could not do it: the button now goes through the store, as before
- (void)serverFailed {
	_storeOnly = YES;
	for (UIView *view in _installingBox.arrangedSubviews) view.hidden = NO;
	[self setInstalling:NO];
	// the window was closed: bring it back with the "update in the store" button
	if (self.onFailed) self.onFailed();
	[_updateButton setTitle:AMUT(@"التحديث من المتجر", @"Update in the Store") forState:UIControlStateNormal];
}

- (void)updateThroughStore {
	_statusLabel.text = AMUT(@"جارٍ فتح المتجر…", @"Opening the store…");
	_hintLabel.text = AMUT(@"سيجهّز المتجر التحديث بشهادتك ثم تظهر نافذة التثبيت.",
	                       @"The store prepares the update, then the install prompt appears.");

	// the store does the work with the subscriber's own certificate
	// the name / version / icon the sheet already shows travel with the link: the store opens the
	// iOS install prompt immediately and resolves the IPA address in parallel (display data only)
	NSMutableString *link = [NSMutableString stringWithFormat:@"%@://update/%@", AMU_SCHEME, AMUEncode(self.bundleId)];
	NSMutableArray<NSString *> *hints = [NSMutableArray array];
	if (self.appName.length) [hints addObject:[NSString stringWithFormat:@"n=%@", AMUEncode(self.appName)]];
	NSString *manifestVersion = self.ipaVersion.length ? self.ipaVersion : self.latestVersion;
	if (manifestVersion.length) [hints addObject:[NSString stringWithFormat:@"v=%@", AMUEncode(manifestVersion)]];
	// which STORE app this is (the store asks the server with the same data)
	NSString *tagName = AMUTag(@"AMStoreName");
	NSString *tagIPA = AMUTag(@"AMStoreIPA");
	if (tagName.length) [hints addObject:[NSString stringWithFormat:@"s=%@", AMUEncode(tagName)]];
	if (tagIPA.length) [hints addObject:[NSString stringWithFormat:@"p=%@", AMUEncode(tagIPA)]];
	NSString *shownName = AMUString([NSBundle mainBundle].infoDictionary[@"CFBundleDisplayName"]);
	if (!shownName.length) shownName = AMUString([NSBundle mainBundle].infoDictionary[@"CFBundleName"]);
	if (shownName.length) [hints addObject:[NSString stringWithFormat:@"d=%@", AMUEncode(shownName)]];
	if (self.iconURL.length) [hints addObject:[NSString stringWithFormat:@"i=%@", AMUEncode(self.iconURL)]];
	if (hints.count) [link appendFormat:@"?%@", [hints componentsJoinedByString:@"&"]];
	NSURL *url = [NSURL URLWithString:link];

	__weak AMUViewController *weakSelf = self;
	[[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
		AMUViewController *strongSelf = weakSelf;
		if (!strongSelf) return;
		if (success) {
			if (strongSelf.onUpdateStarted) strongSelf.onUpdateStarted();
		} else {
			[strongSelf setInstalling:NO];
			[strongSelf showStoreMissing];
		}
	}];
}

- (void)showStoreMissing {
	UIAlertController *alert = [UIAlertController
		alertControllerWithTitle:AMUT(@"تعذّر فتح المتجر", @"Couldn't open the store")
		message:AMUT(@"افتح تطبيق AppMaster وحدّث هذا التطبيق من هناك.",
		             @"Open the AppMaster app and update this app from there.")
		preferredStyle:UIAlertControllerStyleAlert];
	[alert addAction:[UIAlertAction actionWithTitle:AMUT(@"حسناً", @"OK") style:UIAlertActionStyleDefault handler:nil]];
	[self presentViewController:alert animated:YES completion:nil];
}

- (void)tapLater {
	if (self.force) return;
	if (self.onLater) self.onLater();
}

- (void)tapIgnore {
	if (self.force) return;
	if (self.onIgnore) self.onIgnore();
}

@end

#pragma mark - Controller

@interface AMUController : NSObject
+ (instancetype)shared;
- (void)start;
@end

@implementation AMUController {
	UIWindow *_window;
	BOOL _busy;
	NSTimeInterval _lastCheck;
}

+ (instancetype)shared {
	static AMUController *instance;
	static dispatch_once_t once;
	dispatch_once(&once, ^{ instance = [[AMUController alloc] init]; });
	return instance;
}

- (void)start {
	[[NSNotificationCenter defaultCenter] addObserver:self
	                                         selector:@selector(appBecameActive)
	                                             name:UIApplicationDidBecomeActiveNotification
	                                           object:nil];
	// periodic check while the app stays open (the dashboard may publish a new version at any time)
	[NSTimer scheduledTimerWithTimeInterval:45 repeats:YES block:^(NSTimer *timer) {
		if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) [self check];
	}];
	// the dylib is loaded early; if the app is already active by now, check once
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		if ([UIApplication sharedApplication].applicationState == UIApplicationStateActive) [self check];
	});
}

- (void)appBecameActive {
	dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
		[self check];
	});
}

- (NSUserDefaults *)defaults { return [NSUserDefaults standardUserDefaults]; }

- (void)check {
	if (_busy || _window) return;
	NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
	if (now - _lastCheck < 20) return;

	NSString *bundleId = [NSBundle mainBundle].bundleIdentifier;
	NSString *current = AMUCurrentVersion();
	if (!bundleId.length || !current.length) return;

	_busy = YES;
	_lastCheck = now;

	// 1) fresh answer straight from the dashboard's table (what the admin approved / uploaded)
	NSString *shownName = AMUString([NSBundle mainBundle].infoDictionary[@"CFBundleDisplayName"]);
	if (!shownName.length) shownName = AMUString([NSBundle mainBundle].infoDictionary[@"CFBundleName"]);
	NSString *link = [NSString stringWithFormat:@"%@?bundle=%@&store=%@&ipa=%@&dn=%@&t=%.0f", AMU_LATEST, AMUEncode(bundleId),
	                  AMUEncode(AMUTag(@"AMStoreName")), AMUEncode(AMUTag(@"AMStoreIPA")), AMUEncode(shownName), now];
	__weak AMUController *weakSelf = self;
	AMUGet([NSURL URLWithString:link], @{ @"Accept": @"application/json" }, ^(id json) {
		AMUController *strongSelf = weakSelf;
		if (!strongSelf) return;

		if ([json isKindOfClass:[NSDictionary class]] && ((NSDictionary *)json)[@"found"] != nil) {
			NSDictionary *answer = json;
			NSString *version = AMUString(answer[@"version"]);
			if (!AMUBool(answer[@"found"], NO) || !AMUIsNewer(version, current)) {
				strongSelf->_busy = NO;
				return;
			}
			NSDictionary *latest = @{ @"version": version,
			                          @"name": AMUString(answer[@"name"]),
			                          @"icon": AMUString(answer[@"iconURL"]),
			                          @"ipaVersion": AMUString(answer[@"ipaVersion"]),
			                          @"notes": @"" };
			id alert = answer[@"alert"];
			BOOL hasAlert = [alert isKindOfClass:[NSString class]] || [alert isKindOfClass:[NSDictionary class]];
			id settings = hasAlert ? @[ @{ @"value": alert } ] : @[];
			[strongSelf handleLatest:latest settingsJSON:settings bundleId:bundleId current:current];
			return;
		}

		// 2) the fresh endpoint did not answer: fall back to the (cached) store feed
		[strongSelf checkFeedForBundle:bundleId current:current];
	});
}

- (void)checkFeedForBundle:(NSString *)bundleId current:(NSString *)current {
	__weak AMUController *weakSelf = self;
	AMUGet([NSURL URLWithString:AMU_FEED], @{ @"Accept": @"application/json" }, ^(id json) {
		AMUController *strongSelf = weakSelf;
		if (!strongSelf) return;
		NSDictionary *latest = [strongSelf latestFromFeed:json bundleId:bundleId];
		if (!latest || !AMUIsNewer(AMUString(latest[@"version"]), current)) { strongSelf->_busy = NO; return; }

		NSDictionary *headers = @{ @"apikey": AMU_ANON, @"Authorization": [@"Bearer " stringByAppendingString:AMU_ANON] };
		AMUGet([NSURL URLWithString:AMU_SETTINGS], headers, ^(id settingsJSON) {
			[strongSelf handleLatest:latest settingsJSON:settingsJSON bundleId:bundleId current:current];
		});
	});
}

/// Finds this app (by bundle id) in the store feed and returns its newest version info.
- (NSDictionary *)latestFromFeed:(id)json bundleId:(NSString *)bundleId {
	if (![json isKindOfClass:[NSDictionary class]]) return nil;
	NSArray *apps = ((NSDictionary *)json)[@"apps"];
	if (![apps isKindOfClass:[NSArray class]]) return nil;

	// by the store name the app was signed with; old installs: by bundle id, only when it is unambiguous
	NSString *tagName = AMUNorm(AMUTag(@"AMStoreName"));
	NSUInteger sameBundle = 0;
	for (id item in apps) {
		if (![item isKindOfClass:[NSDictionary class]]) continue;
		NSString *feedId = AMUString(((NSDictionary *)item)[@"bundleIdentifier"]);
		if (feedId.length && [feedId caseInsensitiveCompare:bundleId] == NSOrderedSame) sameBundle++;
	}
	for (id item in apps) {
		if (![item isKindOfClass:[NSDictionary class]]) continue;
		NSDictionary *app = item;
		if (tagName.length) {
			if (![AMUNorm(AMUString(app[@"name"])) isEqualToString:tagName]) continue;
		} else {
			NSString *feedId = AMUString(app[@"bundleIdentifier"]);
			if (!feedId.length || [feedId caseInsensitiveCompare:bundleId] != NSOrderedSame || sameBundle != 1) continue;
		}

		NSArray *versions = [app[@"versions"] isKindOfClass:[NSArray class]] ? app[@"versions"] : nil;
		NSDictionary *current = [versions.firstObject isKindOfClass:[NSDictionary class]] ? versions.firstObject : nil;

		NSString *version = AMUString(current[@"version"]);
		if (!version.length) version = AMUString(app[@"version"]);
		if (!version.length) return nil;

		NSString *notes = AMUString(current[@"localizedDescription"]);
		if (!notes.length) notes = AMUString(current[@"versionDescription"]);
		if (!notes.length) notes = AMUString(app[@"versionDescription"]);

		return @{ @"version": version,
		          @"name": AMUString(app[@"name"]),
		          @"icon": AMUString(app[@"iconURL"]),
		          @"notes": notes };
	}
	return nil;
}

- (NSDictionary *)parseSettings:(id)json {
	if (![json isKindOfClass:[NSArray class]] || ![(NSArray *)json count]) return @{};
	id row = [(NSArray *)json firstObject];
	if (![row isKindOfClass:[NSDictionary class]]) return @{};
	id value = row[@"value"];
	if ([value isKindOfClass:[NSString class]]) {
		NSData *data = [(NSString *)value dataUsingEncoding:NSUTF8StringEncoding];
		id object = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
		return [object isKindOfClass:[NSDictionary class]] ? object : @{};
	}
	return [value isKindOfClass:[NSDictionary class]] ? value : @{};
}

- (void)handleLatest:(NSDictionary *)latest settingsJSON:(id)settingsJSON bundleId:(NSString *)bundleId current:(NSString *)current {
	_busy = NO;

	NSDictionary *cfg = [self parseSettings:settingsJSON];
	if (!AMUBool(cfg[@"enabled"], YES)) return;
	BOOL force = NO; // app updates are always optional
	BOOL allowIgnore = AMUBool(cfg[@"allow_ignore"], YES);
	double snoozeHours = MAX(AMUNumber(cfg[@"snooze_hours"], 12), 0.1);

	NSString *version = AMUString(latest[@"version"]);
	NSString *ignoredKey = @"amu.ignored";
	NSString *snoozeKey = @"amu.snooze";
	if ([[[self defaults] stringForKey:ignoredKey] isEqualToString:version] && !force) return;
	if (!force && [[self defaults] doubleForKey:snoozeKey] > [[NSDate date] timeIntervalSince1970]) return;

	NSString *name = AMUString(latest[@"name"]);
	if (!name.length) {
		NSDictionary *info = [NSBundle mainBundle].infoDictionary;
		name = AMUString(info[@"CFBundleDisplayName"]);
		if (!name.length) name = AMUString(info[@"CFBundleName"]);
	}

	AMUViewController *controller = [[AMUViewController alloc] init];
	controller.appName = name;
	controller.latestVersion = version;
	controller.currentVersion = current;
	controller.notes = AMUString(latest[@"notes"]);
	controller.iconURL = AMUString(latest[@"icon"]);
	controller.bundleId = bundleId;
	controller.ipaVersion = AMUString(latest[@"ipaVersion"]);
	controller.force = force;
	controller.allowIgnore = allowIgnore && !force;

	__weak AMUController *weakSelf = self;
	controller.onLater = ^{
		[[weakSelf defaults] setDouble:[[NSDate date] timeIntervalSince1970] + snoozeHours * 3600.0 forKey:snoozeKey];
		[weakSelf dismiss];
	};
	controller.onIgnore = ^{
		[[weakSelf defaults] setObject:version forKey:ignoredKey];
		[weakSelf dismiss];
	};

	controller.onUpdateStarted = ^{
		// the store takes over: don't show the sheet again for a few minutes
		[[weakSelf defaults] setDouble:[[NSDate date] timeIntervalSince1970] + 600.0 forKey:snoozeKey];
		dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
			[weakSelf dismiss];
		});
	};

	__weak AMUViewController *weakController = controller;
	controller.onHide = ^{
		[[weakSelf defaults] setDouble:[[NSDate date] timeIntervalSince1970] + 600.0 forKey:snoozeKey];
		[weakSelf dismiss];
	};
	controller.onFailed = ^{
		AMUViewController *again = weakController;
		AMUController *owner = weakSelf;
		if (again && owner && !owner->_window) [owner present:again];
	};

	[self present:controller];
}

- (void)present:(UIViewController *)controller {
	UIWindowScene *scene = nil;
	if (@available(iOS 13.0, *)) {
		for (UIScene *candidate in [UIApplication sharedApplication].connectedScenes) {
			if ([candidate isKindOfClass:[UIWindowScene class]] && candidate.activationState == UISceneActivationStateForegroundActive) {
				scene = (UIWindowScene *)candidate;
				break;
			}
		}
	}

	UIWindow *window = nil;
	if (@available(iOS 13.0, *)) {
		if (scene) window = [[UIWindow alloc] initWithWindowScene:scene];
	}
	if (!window) window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];

	window.windowLevel = UIWindowLevelAlert + 1000;
	window.rootViewController = controller;
	window.backgroundColor = [UIColor clearColor];
	window.hidden = NO;
	_window = window;
}

- (void)dismiss {
	_window.hidden = YES;
	_window.rootViewController = nil;
	_window = nil;
}

@end

#pragma mark - Entry point

__attribute__((constructor))
static void AMUInit(void) {
	dispatch_async(dispatch_get_main_queue(), ^{
		[[AMUController shared] start];
	});
}
