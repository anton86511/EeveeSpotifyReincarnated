#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <objc/runtime.h>

// Independent file manager. It never reads Spotify's cache, session, private APIs or content keys.
static const int64_t PADMaxBytes = 200LL * 1024 * 1024;
static NSString * const PADItemID = @"pixie.authorized.downloads";

static BOOL PADSupportedExtension(NSString *ext) {
    return [@[@"mp3", @"m4a", @"aac", @"wav", @"flac", @"aif", @"aiff", @"ogg", @"opus", @"caf"] containsObject:ext.lowercaseString];
}

static BOOL PADAllowedURL(NSURL *url) {
    if (![url.scheme.lowercaseString isEqualToString:@"https"] || !url.host.length || url.user.length || url.password.length) return NO;
    NSString *host = url.host.lowercaseString;
    if ([host hasSuffix:@"."]) host = [host substringToIndex:host.length - 1];
    for (NSString *domain in @[@"spotify.com", @"spotifycdn.com", @"spotifycdn.net", @"scdn.co", @"pscdn.co", @"spoti.fi"]) {
        if ([host isEqualToString:domain] || [host hasSuffix:[@"." stringByAppendingString:domain]]) return NO;
    }
    return YES;
}

static NSURL *PADDirectory(NSError **error) {
    NSURL *base = [[NSFileManager defaultManager] URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    NSURL *dir = [base URLByAppendingPathComponent:@"PixieAuthorizedAudio" isDirectory:YES];
    if (![[NSFileManager defaultManager] createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:error]) return nil;
    return dir;
}

static NSError *PADError(NSString *message) {
    return [NSError errorWithDomain:@"PixieAuthorizedAudio" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
}

static BOOL PADCopyAudio(NSURL *source, NSString *name, NSError **error) {
    name = name.lastPathComponent;
    NSString *ext = name.pathExtension.lowercaseString;
    if (!PADSupportedExtension(ext)) { if (error) *error = PADError(@"不支援此音訊格式。"); return NO; }
    NSNumber *size = nil;
    if (![source getResourceValue:&size forKey:NSURLFileSizeKey error:error]) return NO;
    if (!size || size.longLongValue <= 0 || size.longLongValue > PADMaxBytes) { if (error) *error = PADError(@"檔案必須介於 1 位元組及 200 MB 之間。"); return NO; }
    NSURL *dir = PADDirectory(error);
    if (!dir) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *stem = name.stringByDeletingPathExtension;
    if (!stem.length || [stem hasPrefix:@"."]) stem = @"Audio";
    NSURL *target = [dir URLByAppendingPathComponent:[stem stringByAppendingPathExtension:ext]];
    for (NSUInteger i = 2; [fm fileExistsAtPath:target.path]; i++) {
        target = [dir URLByAppendingPathComponent:[[NSString stringWithFormat:@"%@ (%lu)", stem, (unsigned long)i] stringByAppendingPathExtension:ext]];
    }
    return [fm copyItemAtURL:source toURL:target error:error];
}

@interface PADController : UITableViewController <UIDocumentPickerDelegate, UIDocumentInteractionControllerDelegate, NSURLSessionDownloadDelegate>
@property(nonatomic, strong) NSArray<NSURL *> *files;
@property(nonatomic, strong) UILabel *status;
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSURLSessionDownloadTask *task;
@property(nonatomic, strong) UIDocumentInteractionController *preview;
@property(nonatomic, strong) NSError *downloadError;
@property(nonatomic, copy) NSString *downloadName;
@property(nonatomic) BOOL savedDownload;
@end

@implementation PADController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"授權音樂下載";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemAdd target:self action:@selector(addAudio)];
    if (self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(closePage)];
    }
    self.status = [[UILabel alloc] initWithFrame:CGRectMake(16, 4, self.tableView.bounds.size.width - 32, 70)];
    self.status.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    self.status.numberOfLines = 3;
    self.status.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.status.textColor = UIColor.secondaryLabelColor;
    self.status.textAlignment = NSTextAlignmentCenter;
    UIView *header = [[UIView alloc] initWithFrame:CGRectMake(0, 0, self.tableView.bounds.size.width, 78)];
    [header addSubview:self.status];
    self.tableView.tableHeaderView = header;
    self.status.text = @"僅匯入自己擁有或取得下載授權的音訊。\n檔案儲存在 App 內，與 Spotify 離線快取分開。";
    [self reloadFiles];
}
- (void)closePage { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)reloadFiles {
    NSURL *dir = PADDirectory(NULL);
    NSArray *all = dir ? [[NSFileManager defaultManager] contentsOfDirectoryAtURL:dir includingPropertiesForKeys:@[NSURLFileSizeKey] options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL] : nil;
    NSPredicate *audio = [NSPredicate predicateWithBlock:^BOOL(NSURL *url, NSDictionary *bindings) { return PADSupportedExtension(url.pathExtension); }];
    self.files = [[all filteredArrayUsingPredicate:audio] sortedArrayUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) { return [a.lastPathComponent localizedStandardCompare:b.lastPathComponent]; }] ?: @[];
    [self.tableView reloadData];
}
- (void)showError:(NSString *)message {
    self.status.text = message;
    if (!self.view.window || self.presentedViewController) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"音樂管理" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"確定" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)addAudio {
    if (self.task) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"下載進行中" message:@"要取消目前的下載嗎？" preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"繼續下載" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"取消下載" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) { [self.task cancel]; }]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"新增授權音訊" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    [alert addAction:[UIAlertAction actionWithTitle:@"從檔案匯入" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self importAudio]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"下載 HTTPS 音訊檔" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { [self askURL]; }]];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    alert.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)importAudio {
    UIDocumentPickerViewController *picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeAudio] asCopy:YES];
    picker.allowsMultipleSelection = YES;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}
- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    self.status.text = @"匯入中…";
    self.navigationItem.rightBarButtonItem.enabled = NO;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        NSUInteger count = 0;
        NSMutableArray *errors = [NSMutableArray array];
        for (NSURL *url in urls) {
            BOOL scoped = [url startAccessingSecurityScopedResource];
            NSError *error = nil;
            if (PADCopyAudio(url,url.lastPathComponent,&error)) count++;
            else [errors addObject:error.localizedDescription ?: @"匯入失敗"];
            if (scoped) [url stopAccessingSecurityScopedResource];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.navigationItem.rightBarButtonItem.enabled = YES;
            self.status.text = [NSString stringWithFormat:@"已匯入 %lu 個檔案。",(unsigned long)count];
            [self reloadFiles];
            if (errors.count) [self showError:[errors componentsJoinedByString:@"\n"]];
        });
    });
}
- (void)askURL {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"下載授權音訊" message:@"輸入你有權下載的音訊檔 HTTPS 直連網址。不支援 Spotify 串流、快取或受保護的音訊。" preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) { field.placeholder = @"https://…/audio.mp3"; field.keyboardType = UIKeyboardTypeURL; field.autocapitalizationType = UITextAutocapitalizationTypeNone; field.autocorrectionType = UITextAutocorrectionTypeNo; }];
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"確認授權並下載" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *input = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSURL *url = [NSURL URLWithString:input ?: @""];
        if (!PADAllowedURL(url)) { [self showError:@"請輸入允許的 HTTPS 音訊檔網址。"]; return; }
        [self startURL:url];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}
- (void)startURL:(NSURL *)url {
    self.savedDownload = NO;
    self.downloadError = nil;
    self.downloadName = url.lastPathComponent;
    NSURLSessionConfiguration *config = NSURLSessionConfiguration.ephemeralSessionConfiguration;
    config.HTTPCookieStorage = nil;
    config.HTTPShouldSetCookies = NO;
    config.URLCredentialStorage = nil;
    config.timeoutIntervalForRequest = 60;
    config.timeoutIntervalForResource = 600;
    self.session = [NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:NSOperationQueue.mainQueue];
    self.task = [self.session downloadTaskWithURL:url];
    self.status.text = @"開始下載…";
    [self.task resume];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completionHandler {
    if (!PADAllowedURL(request.URL)) { self.downloadError = PADError(@"已封鎖不允許的重新導向。"); completionHandler(nil); return; }
    completionHandler(request);
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)total totalBytesExpectedToWrite:(int64_t)expected {
    if (total > PADMaxBytes || expected > PADMaxBytes) { self.downloadError = PADError(@"下載超過 200 MB 限制。"); [task cancel]; return; }
    if (expected > 0) self.status.text = [NSString stringWithFormat:@"下載中 %.0f%%",100.0*(double)total/(double)expected];
    else self.status.text = [NSString stringWithFormat:@"下載中 %.1f MB",total/1048576.0];
}
- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task didFinishDownloadingToURL:(NSURL *)location {
    if (self.downloadError) return;
    NSHTTPURLResponse *response = (NSHTTPURLResponse *)task.response;
    if (![response isKindOfClass:NSHTTPURLResponse.class] || response.statusCode < 200 || response.statusCode >= 300 || !PADAllowedURL(response.URL)) { self.downloadError = PADError(@"下載伺服器回應無效。"); return; }
    NSString *mime = response.MIMEType.lowercaseString;
    if (![mime hasPrefix:@"audio/"] && ![mime isEqualToString:@"application/octet-stream"] && ![mime isEqualToString:@"application/ogg"]) { self.downloadError = PADError(@"網址沒有傳回音訊檔案。"); return; }
    NSString *name = response.suggestedFilename;
    if (!PADSupportedExtension(name.pathExtension)) name = response.URL.lastPathComponent;
    if (!PADSupportedExtension(name.pathExtension)) name = self.downloadName;
    NSError *error = nil;
    self.savedDownload = PADCopyAudio(location,name,&error);
    self.downloadError = error;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSError *failure = self.downloadError ?: error;
    self.task = nil; self.session = nil;
    [session finishTasksAndInvalidate];
    [self reloadFiles];
    if (self.savedDownload) self.status.text = @"下載完成。";
    else if (failure.code == NSURLErrorCancelled && !self.downloadError) self.status.text = @"已取消下載。";
    else [self showError:failure.localizedDescription ?: @"下載未完成。"];
}
- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.files.count; }
- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"PADAudio"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"PADAudio"];
    NSURL *url = self.files[indexPath.row];
    NSNumber *size = nil; [url getResourceValue:&size forKey:NSURLFileSizeKey error:NULL];
    cell.textLabel.text = url.lastPathComponent;
    cell.detailTextLabel.text = [NSByteCountFormatter stringFromByteCount:size.longLongValue countStyle:NSByteCountFormatterCountStyleFile];
    cell.imageView.image = [UIImage systemImageNamed:@"music.note"];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSURL *url = self.files[indexPath.row];
    self.preview = [UIDocumentInteractionController interactionControllerWithURL:url];
    self.preview.delegate = self;
    if (![self.preview presentPreviewAnimated:YES]) {
        UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[url] applicationActivities:nil];
        share.popoverPresentationController.sourceView = [tableView cellForRowAtIndexPath:indexPath] ?: tableView;
        [self presentViewController:share animated:YES completion:nil];
    }
}
- (UIViewController *)documentInteractionControllerViewControllerForPreview:(UIDocumentInteractionController *)controller { return self; }
- (void)documentInteractionControllerDidEndPreview:(UIDocumentInteractionController *)controller { self.preview = nil; }
- (void)tableView:(UITableView *)tableView commitEditingStyle:(UITableViewCellEditingStyle)style forRowAtIndexPath:(NSIndexPath *)indexPath {
    if (style != UITableViewCellEditingStyleDelete) return;
    NSError *error = nil;
    if (![[NSFileManager defaultManager] removeItemAtURL:self.files[indexPath.row] error:&error]) [self showError:error.localizedDescription ?: @"刪除失敗"];
    [self reloadFiles];
}
@end

// Add one independent entry to the existing Eevee settings controller. Keep its original methods and items.
static char PADHostKey;
@interface PADWeakHost : NSObject
@property(nonatomic, weak) UIViewController *host;
@end
@implementation PADWeakHost
@end

@interface PADEntry : NSObject
+ (void)openFromButton:(UIBarButtonItem *)sender;
@end
@implementation PADEntry
+ (void)openFromButton:(UIBarButtonItem *)sender {
    PADWeakHost *box = objc_getAssociatedObject(sender, &PADHostKey);
    UIViewController *host = box.host;
    if (!host || !host.view.window || host.presentedViewController) return;
    PADController *controller = [[PADController alloc] initWithStyle:UITableViewStyleInsetGrouped];
    if (host.navigationController) [host.navigationController pushViewController:controller animated:YES];
    else [host presentViewController:[[UINavigationController alloc] initWithRootViewController:controller] animated:YES completion:nil];
}
@end

static void (*PADOriginalAppear)(UIViewController *, SEL, BOOL);
static void PADSettingsAppear(UIViewController *host, SEL selector, BOOL animated) {
    if (PADOriginalAppear) PADOriginalAppear(host,selector,animated);
    NSMutableArray *items = [host.navigationItem.rightBarButtonItems mutableCopy] ?: [NSMutableArray array];
    for (UIBarButtonItem *item in items) if ([item.accessibilityIdentifier isEqualToString:PADItemID]) return;
    UIBarButtonItem *button = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"arrow.down.circle"] style:UIBarButtonItemStylePlain target:PADEntry.class action:@selector(openFromButton:)];
    button.accessibilityIdentifier = PADItemID;
    button.accessibilityLabel = @"授權音樂下載管理";
    PADWeakHost *box = [PADWeakHost new];
    box.host = host;
    objc_setAssociatedObject(button,&PADHostKey,box,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [items addObject:button];
    host.navigationItem.rightBarButtonItems = items;
}

static void PADInstall(void) {
    static BOOL installed = NO;
    if (installed) return;
    Class settings = NSClassFromString(@"EeveeSpotify.EeveeSettingsViewController") ?: NSClassFromString(@"_TtC12EeveeSpotify27EeveeSettingsViewController");
    if (!settings) return;
    SEL selector = @selector(viewDidAppear:);
    Method original = class_getInstanceMethod(settings,selector);
    if (!original) return;
    PADOriginalAppear = (void *)method_getImplementation(original);
    if (!class_addMethod(settings,selector,(IMP)PADSettingsAppear,method_getTypeEncoding(original))) {
        class_replaceMethod(settings,selector,(IMP)PADSettingsAppear,method_getTypeEncoding(original));
    }
    installed = YES;
}

__attribute__((constructor)) static void PADInitialize(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        PADInstall();
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:NSOperationQueue.mainQueue usingBlock:^(__unused NSNotification *note) { PADInstall(); }];
    });
}
