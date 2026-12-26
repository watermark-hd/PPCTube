/*
 * PPC向け軽量YouTubeクライアント（Mac OS X 10.4 Tiger / Objective-C 1.0）
 *
 * 検索・解析・通信は常駐ワーカー（worker.py）に任せ、
 * このアプリは一覧の表示と再生だけを受け持つ。
 * 映像と音声の展開はplayer.c（FFmpeg）、表示はOpenGL、音はCoreAudioで行う。
 * QuickTimeは360pの展開でG4をほぼ使い切り、発熱が大きいため使わない。
 */
#import <Cocoa/Cocoa.h>
#include <Carbon/Carbon.h>
#include <AudioUnit/AudioUnit.h>
#include <CoreAudio/CoreAudio.h>
#include <OpenGL/gl.h>
#include <OpenGL/glext.h>
#include <signal.h>
#include <sys/types.h>
#include <sys/sysctl.h>
#include "player.h"

/* 画面の文言。日本語をそのまま鍵にして、Macの言語に合う訳をLocalizable.stringsから引く。
 * gcc 4.0は @"日本語" を正しく扱えないため、UTF-8から変換する */
#define J(s) [[NSBundle mainBundle] localizedStringForKey:[NSString stringWithUTF8String:(s)] value:nil table:nil]

#define ROW_HEIGHT   68.0   /* 動画の行 */
#define WORD_HEIGHT  26.0   /* 検索ワードの行 */
#define CHANNEL_HEIGHT 42.0 /* チャンネルの行 */
#define LIST_MIN     224.0  /* 一覧の最小の幅（4つのタブが収まる幅） */
#define MOVIE_MIN    400.0  /* 映像側の最小の幅 */
#define TABS_EDGE    7.0    /* タブ全体の幅のうち、区切りと両端が占める分 */
#define LIST_PAGE    10     /* 一覧を1回に増やす件数（worker.pyと同じ） */
#define HISTORY_MAX  200    /* 視聴履歴に残す件数 */
#define SEARCHES_MAX 50     /* 検索履歴に残す件数 */
#define PREPARE_TOP  2      /* 検索後に先読みする件数 */

/* ---- 一覧の1行（サムネイル・題名・チャンネル・長さ）を描くセル ---- */
@interface VideoCell : NSCell
@end

@implementation VideoCell

/* 検索ワードかチャンネルの行 */
- (void)drawEntry:(NSDictionary *)entry frame:(NSRect)frame inView:(NSView *)view
{
    BOOL selected = [self isHighlighted] && [[view window] isKeyWindow]
                    && [[view window] firstResponder] == view;
    NSMutableParagraphStyle *one = [[[NSMutableParagraphStyle alloc] init] autorelease];
    [one setLineBreakMode:NSLineBreakByTruncatingTail];
    NSColor *color = selected ? [NSColor alternateSelectedControlTextColor] : [NSColor controlTextColor];
    float x = frame.origin.x + 6, w = frame.size.width - 10;
    [[entry objectForKey:@"title"] drawInRect:NSMakeRect(x, frame.origin.y + 4, w, 18)
        withAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
            [NSFont systemFontOfSize:13], NSFontAttributeName,
            color, NSForegroundColorAttributeName, one, NSParagraphStyleAttributeName, nil]];
    if ([[entry objectForKey:@"kind"] isEqualToString:@"channel"])
        [J("チャンネル") drawInRect:NSMakeRect(x, frame.origin.y + 22, w, 16)
            withAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
                [NSFont systemFontOfSize:11], NSFontAttributeName,
                selected ? color : [NSColor grayColor], NSForegroundColorAttributeName, nil]];
}

- (void)drawInteriorWithFrame:(NSRect)frame inView:(NSView *)view
{
    NSDictionary *item = [self objectValue];
    if (![item isKindOfClass:[NSDictionary class]]) return;

    if (![item objectForKey:@"id"]) {
        [self drawEntry:item frame:frame inView:view];
        return;
    }

    /* 一覧が狭いときは、題名の場所を確保するためにサムネイルを小さくする */
    BOOL narrow = frame.size.width < 260;
    NSRect box = NSMakeRect(frame.origin.x + 4, frame.origin.y + 4, narrow ? 71 : 107, narrow ? 40 : 60);
    NSImage *image = [item objectForKey:@"image"];
    if (image) {
        [image setFlipped:[view isFlipped]];
        NSSize s = [image size];
        [image drawInRect:box fromRect:NSMakeRect(0, 0, s.width, s.height)
                operation:NSCompositeCopy fraction:1.0];
    } else {
        [[NSColor lightGrayColor] set];
        NSRectFill(box);
    }

    /* 一覧が操作対象でないときの選択色は薄い灰色なので、文字は黒のままにする */
    BOOL selected = [self isHighlighted] && [[view window] isKeyWindow]
                    && [[view window] firstResponder] == view;
    NSColor *text = selected ? [NSColor alternateSelectedControlTextColor] : [NSColor controlTextColor];
    NSColor *sub = selected ? text : [NSColor grayColor];
    NSMutableParagraphStyle *style = [[[NSMutableParagraphStyle alloc] init] autorelease];
    [style setLineBreakMode:NSLineBreakByWordWrapping];
    NSMutableParagraphStyle *one = [[[NSMutableParagraphStyle alloc] init] autorelease];
    [one setLineBreakMode:NSLineBreakByTruncatingTail];

    float x = NSMaxX(box) + 8, w = NSMaxX(frame) - x - 4;
    if (w < 20) return;
    [[item objectForKey:@"title"] drawInRect:NSMakeRect(x, frame.origin.y + 4, w, 34)
        withAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
            [NSFont boldSystemFontOfSize:12], NSFontAttributeName,
            text, NSForegroundColorAttributeName,
            style, NSParagraphStyleAttributeName, nil]];
    [[item objectForKey:@"detail"] drawInRect:NSMakeRect(x, frame.origin.y + 44, w, 16)
        withAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
            [NSFont systemFontOfSize:11], NSFontAttributeName,
            sub, NSForegroundColorAttributeName,
            one, NSParagraphStyleAttributeName, nil]];
}

@end

/* ---- Returnキーで開き、Deleteキーか右クリックで削除できる一覧 ---- */
@interface VideoTable : NSTableView
{
    NSString *hint;             /* 一覧が空のときに出す案内 */
}
- (void)setHint:(NSString *)text;
@end

@implementation VideoTable

- (void)setHint:(NSString *)text
{
    [text retain];
    [hint release];
    hint = text;
    [self setNeedsDisplay:YES];
}

- (void)drawRect:(NSRect)rect
{
    [super drawRect:rect];
    if (!hint || [self numberOfRows] > 0) return;
    NSMutableParagraphStyle *style = [[[NSMutableParagraphStyle alloc] init] autorelease];
    [style setAlignment:NSCenterTextAlignment];
    [hint drawInRect:NSMakeRect(10, 40, [self bounds].size.width - 20, 90)
      withAttributes:[NSDictionary dictionaryWithObjectsAndKeys:
          [NSFont systemFontOfSize:12], NSFontAttributeName,
          [NSColor grayColor], NSForegroundColorAttributeName,
          style, NSParagraphStyleAttributeName, nil]];
}

- (void)keyDown:(NSEvent *)event
{
    NSString *key = [event charactersIgnoringModifiers];
    unichar c = [key length] ? [key characterAtIndex:0] : 0;
    if (c == NSCarriageReturnCharacter || c == NSEnterCharacter)
        [NSApp sendAction:[self doubleAction] to:[self target] from:self];
    else if (c == NSDeleteCharacter || c == NSBackspaceCharacter || c == NSDeleteFunctionKey)
        [NSApp sendAction:@selector(removeSelected:) to:[self target] from:self];
    else
        [super keyDown:event];
}

/* 右クリックした行を選んでからメニューを出す */
- (NSMenu *)menuForEvent:(NSEvent *)event
{
    int row = [self rowAtPoint:[self convertPoint:[event locationInWindow] fromView:nil]];
    if (row < 0) return nil;
    [[self window] makeFirstResponder:self];
    [self selectRow:row byExtendingSelection:NO];
    return [self menu];
}

@end

/* ---- 全画面用の枠のないウインドウ ---- */
@interface FullScreenWindow : NSWindow
@end

@implementation FullScreenWindow
- (BOOL)canBecomeKeyWindow { return YES; }      /* 枠がないと、標準ではキー入力を受け取れない */
@end

/* ---- 映像の表示（縦横比を保ってOpenGLで拡大縮小する） ---- */
@interface VideoView : NSOpenGLView
{
    GLuint textures[PLAYER_SLOTS], texture;
    int width, height;          /* 現在の映像の寸法。0なら黒画面 */
    id controller;
}
- (void)setController:(id)object;
- (void)showFrame:(PlayerFrame *)frame;
- (void)clear;
@end

@implementation VideoView

- (id)initWithFrame:(NSRect)frame
{
    NSOpenGLPixelFormatAttribute attributes[] = {
        NSOpenGLPFADoubleBuffer, NSOpenGLPFAAccelerated, NSOpenGLPFAColorSize, 24, 0 };
    NSOpenGLPixelFormat *format = [[[NSOpenGLPixelFormat alloc] initWithAttributes:attributes] autorelease];
    return [super initWithFrame:frame pixelFormat:format];
}

- (void)setController:(id)object { controller = object; }
- (BOOL)acceptsFirstResponder { return YES; }

- (void)mouseDown:(NSEvent *)event
{
    [[self window] makeFirstResponder:self];
    /* ダブルクリックは全画面の切り替え。1回目のクリックで変わった再生状態は元に戻る */
    [controller performSelector:@selector(togglePlay:) withObject:self];
    if ([event clickCount] == 2)
        [controller performSelector:@selector(toggleFullScreen:) withObject:self];
}

- (void)keyDown:(NSEvent *)event
{
    NSString *key = [event charactersIgnoringModifiers];
    unichar c = [key length] ? [key characterAtIndex:0] : 0;
    if (c == ' ') [controller performSelector:@selector(togglePlay:) withObject:self];
    else if (c == NSLeftArrowFunctionKey) [controller performSelector:@selector(skipBack:) withObject:self];
    else if (c == NSRightArrowFunctionKey) [controller performSelector:@selector(skipForward:) withObject:self];
    else if (c == 'f' || c == 'F') [controller performSelector:@selector(toggleFullScreen:) withObject:self];
    else if (c == 27) [controller performSelector:@selector(leaveFullScreen:) withObject:self];
    else [super keyDown:event];
}

- (void)drawRect:(NSRect)rect
{
    NSSize view = [self bounds].size;
    [[self openGLContext] makeCurrentContext];
    glViewport(0, 0, (GLsizei)view.width, (GLsizei)view.height);
    glClearColor(0, 0, 0, 1);
    glClear(GL_COLOR_BUFFER_BIT);
    if (width > 0 && height > 0) {
        float w = 1, h = 1, a = (view.width * height) / (view.height * width);
        if (a > 1) w = 1 / a; else h = a;
        glEnable(GL_TEXTURE_RECTANGLE_EXT);
        glBindTexture(GL_TEXTURE_RECTANGLE_EXT, texture);
        glColor3f(1, 1, 1);
        glBegin(GL_QUADS);
        glTexCoord2f(0, 0);          glVertex2f(-w, h);
        glTexCoord2f(width, 0);      glVertex2f(w, h);
        glTexCoord2f(width, height); glVertex2f(w, -h);
        glTexCoord2f(0, height);     glVertex2f(-w, -h);
        glEnd();
        glDisable(GL_TEXTURE_RECTANGLE_EXT);
    }
    [[self openGLContext] flushBuffer];
}

/* コピーを避けるため、バッファごとにテクスチャを作り、グラフィックチップに直接読ませる */
- (void)showFrame:(PlayerFrame *)frame
{
    const GLenum target = GL_TEXTURE_RECTANGLE_EXT;
    [[self openGLContext] makeCurrentContext];
    texture = textures[frame->slot];
    width = frame->width;
    height = frame->height;
    if (texture) {
        glBindTexture(target, texture);
        glPixelStorei(GL_UNPACK_CLIENT_STORAGE_APPLE, GL_TRUE);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, frame->stride / 2);
        glTexSubImage2D(target, 0, 0, 0, frame->stride / 2, height,
                        GL_YCBCR_422_APPLE, GL_UNSIGNED_SHORT_8_8_REV_APPLE, frame->pixels);
    } else {
        glGenTextures(1, &textures[frame->slot]);
        texture = textures[frame->slot];
        glBindTexture(target, texture);
        glTextureRangeAPPLE(target, frame->stride * height, frame->pixels);
        glTexParameteri(target, GL_TEXTURE_STORAGE_HINT_APPLE, GL_STORAGE_SHARED_APPLE);
        glPixelStorei(GL_UNPACK_CLIENT_STORAGE_APPLE, GL_TRUE);
        glPixelStorei(GL_UNPACK_ROW_LENGTH, frame->stride / 2);
        glTexParameteri(target, GL_TEXTURE_MIN_FILTER, GL_LINEAR);
        glTexParameteri(target, GL_TEXTURE_MAG_FILTER, GL_LINEAR);
        glTexParameteri(target, GL_TEXTURE_WRAP_S, GL_CLAMP_TO_EDGE);
        glTexParameteri(target, GL_TEXTURE_WRAP_T, GL_CLAMP_TO_EDGE);
        glTexImage2D(target, 0, GL_RGB, frame->stride / 2, height, 0,
                     GL_YCBCR_422_APPLE, GL_UNSIGNED_SHORT_8_8_REV_APPLE, frame->pixels);
    }
    [self drawRect:[self bounds]];
}

/* 再生エンジンがバッファを解放する前に必ず呼ぶ */
- (void)clear
{
    [[self openGLContext] makeCurrentContext];
    glFinish();
    glDeleteTextures(PLAYER_SLOTS, textures);
    memset(textures, 0, sizeof textures);
    texture = width = height = 0;
    [self setNeedsDisplay:YES];
}

@end

/* ---- 音声の出力 ---- */
static OSStatus renderAudio(void *player, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *time,
                            UInt32 bus, UInt32 frames, AudioBufferList *data)
{
    player_read_audio((Player *)player, (float *)data->mBuffers[0].mData, frames);
    return noErr;
}

/* ---- アプリ本体 ---- */
enum { TAB_RESULTS, TAB_SEARCHES, TAB_HISTORY, TAB_BOOKMARKS, TAB_COUNT };

@interface AppController : NSObject
{
    NSWindow *window;
    NSSearchField *searchField;
    VideoTable *table;
    NSTextField *status;
    NSProgressIndicator *spinner;
    VideoView *movieView;
    NSButton *playButton;
    NSSlider *seekBar, *volumeBar;
    NSTextField *timeLabel;
    NSPopUpButton *qualityMenu;
    NSString *playNote;         /* 選んだ画質で再生できないときの案内（通常はnil） */
    NSButton *fullScreenButton;
    NSSplitView *split;
    NSView *listPane, *moviePane;
    NSWindow *fullScreen;       /* 全画面のときだけある */
    NSRect movieFrame;          /* 全画面から戻るときの位置 */
    NSString *currentQuality;   /* 選択中の画質 */
    double resumeAt;            /* 画質を切り替えたときの再開位置 */
    BOOL resumePaused;
    Player *player;
    AudioUnit audio;
    BOOL audioRunning;
    int shownState;             /* 画面に反映済みの状態 */
    int uiCount;

    NSTask *worker;
    NSFileHandle *toWorker;
    NSFileHandle *fromWorker;
    NSMutableData *buffer;      /* 行の途中まで届いたデータ */

    int tab;                    /* 表示中のタブ */
    NSMutableArray *items;      /* 表示中の一覧。次の3つのどれか */
    NSMutableArray *results;    /* 「検索結果」：検索かチャンネルの動画 */
    NSMutableArray *watched;    /* 「視聴履歴」：historyのうち表示する分 */
    NSMutableArray *entries;    /* 「検索履歴」「ブックマーク」の行 */
    int searchNumber;           /* 「検索結果」の一覧を開くたびに増える番号 */
    BOOL resultsMore;           /* 「検索結果」の一覧に続きがある */
    float resultsTop;           /* 「検索結果」のスクロール位置 */
    NSDictionary *openList;     /* 「検索結果」に開いている検索ワードかチャンネル */
    NSMutableArray *bookmarks;  /* 動画とチャンネル。新しい順 */
    NSMutableArray *searches;   /* 検索した言葉。新しい順 */
    NSMutableArray *history;    /* 再生した動画。新しい順 */
    NSSegmentedControl *tabs;
    NSButton *bottomButton;     /* 「次の10件」か「削除」 */
    NSString *playingID;        /* 最後に再生を選んだ動画 */
    NSTimer *playTimer;
    BOOL waitingURL;            /* PLAYを送って返事を待っている */
    BOOL quitting;
    NSString *partsVersion;     /* 使用中のyt-dlpの版 */
    BOOL partsUpdated;          /* 内蔵ではなく、あとから入れた版を使っている */
    BOOL updating;              /* 新しい版を受け取っている */
    BOOL askedUpdate;           /* 再生の失敗をきっかけに、もう調べた */
    BOOL manualUpdate;          /* メニューから調べた */
    NSString *readyNote;        /* ワーカーの準備ができたら出す知らせ */

    NSString *autotest;         /* 開発用：自動計測の検索語（通常はnil） */
    NSDate *clicked;
    NSTimer *logTimer;
}
- (void)handle:(NSArray *)fields;
- (void)handleUpdate:(NSArray *)fields;
- (void)suggestUpdate;
- (void)checkUpdate:(id)sender;
- (void)revertUpdate:(id)sender;
- (void)openMovie:(NSArray *)urls;
- (void)requestPlay;
- (void)tick:(NSTimer *)timer;
- (void)updateControls;
- (void)startAudio;
- (void)stopAudio;
- (void)buildMenu;
- (NSString *)timeText:(double)seconds;
- (void)moreHistory;
- (BOOL)isPlaying;
- (void)logPosition:(NSTimer *)timer;
- (void)search:(id)sender;
- (void)openEntry:(NSDictionary *)entry;
- (NSDictionary *)entry:(NSString *)kind value:(NSString *)value title:(NSString *)title;
- (NSDictionary *)bookmarkOfKind:(NSString *)kind value:(NSString *)value;
- (NSDictionary *)selectedRowItem;
- (void)saveLibrary;
- (NSString *)libraryPath;
- (void)showTab:(int)next;
- (void)updateBottomButton;
- (void)more:(id)sender;
- (void)startWorker;
- (void)closeMovie;
- (void)addHistory:(NSDictionary *)item;
- (void)addVideo:(id)sender;
- (void)addChannel:(id)sender;
- (void)removeSelected:(id)sender;
- (void)clearSearches:(id)sender;
- (void)clearHistory:(id)sender;
- (void)openSelected:(id)sender;
- (void)playSelected:(id)sender;
- (NSString *)quality;
- (NSString *)qualityNote:(NSURL *)url;
- (void)togglePlay:(id)sender;
- (void)changeVolume:(id)sender;
- (void)seek:(id)sender;
- (void)focusSearch:(id)sender;
- (void)changeQuality:(id)sender;
- (void)toggleFullScreen:(id)sender;
- (void)leaveFullScreen:(id)sender;
@end

@implementation AppController

- (void)setStatus:(NSString *)text busy:(BOOL)busy
{
    [status setStringValue:text];
    if (busy) [spinner startAnimation:nil];
    else [spinner stopAnimation:nil];
}

/* ---- ワーカーとの通信 ---- */

- (void)send:(NSString *)command with:(NSString *)first and:(NSString *)second
{
    if (!toWorker) return;
    NSMutableArray *fields = [NSMutableArray arrayWithObject:command];
    if (first) [fields addObject:first];
    if (second) [fields addObject:second];
    NSString *line = [[fields componentsJoinedByString:@"\t"] stringByAppendingString:@"\n"];
    NS_DURING
        [toWorker writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
    NS_HANDLER
        [self setStatus:J("ワーカーに接続できません。アプリを起動し直してください") busy:NO];
    NS_ENDHANDLER
}

- (void)startWorker
{
    /* Python、yt-dlp、QuickJS、証明書はすべてアプリに内蔵している */
    NSString *resources = [[NSBundle mainBundle] resourcePath];
    NSString *python = [resources stringByAppendingPathComponent:@"python/bin/python3.12"];
    NSString *qjs = [resources stringByAppendingPathComponent:@"qjs"];
    NSString *script = [resources stringByAppendingPathComponent:@"worker.py"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isExecutableFileAtPath:python] || ![fm isExecutableFileAtPath:qjs] || ![fm fileExistsAtPath:script]) {
        [self setStatus:J("内蔵の部品が見つかりません。アプリを入れ直してください") busy:NO];
        return;
    }
    NSString *caches = [[NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES)
                         objectAtIndex:0] stringByAppendingPathComponent:@"PPCTube"];
    NSMutableDictionary *env = [NSMutableDictionary dictionaryWithDictionary:[[NSProcessInfo processInfo] environment]];
    [env setObject:caches forKey:@"PPCTUBE_DATA"];
    [env setObject:qjs forKey:@"PPCTUBE_QJS"];
    [env setObject:[resources stringByAppendingPathComponent:@"cert.pem"] forKey:@"SSL_CERT_FILE"];
    [env setObject:[[[[NSBundle mainBundle] preferredLocalizations] objectAtIndex:0] hasPrefix:@"ja"] ? @"ja" : @"en"
            forKey:@"PPCTUBE_LANG"];
    [env setObject:[[[self libraryPath] stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"Components"]
            forKey:@"PPCTUBE_PARTS"];
    NSPipe *input = [NSPipe pipe], *output = [NSPipe pipe];
    worker = [[NSTask alloc] init];
    [worker setLaunchPath:python];
    /* -I：利用者のPythonの設定や部品に影響されない　-B：アプリの中に書き込まない */
    [worker setArguments:[NSArray arrayWithObjects:@"-I", @"-B", script, nil]];
    [worker setEnvironment:env];
    [worker setStandardInput:input];
    [worker setStandardOutput:output];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    fromWorker = [[output fileHandleForReading] retain];
    [nc addObserver:self selector:@selector(workerOutput:)
               name:NSFileHandleReadCompletionNotification object:fromWorker];
    [nc addObserver:self selector:@selector(workerEnded:)
               name:NSTaskDidTerminateNotification object:worker];
    NS_DURING
        [worker launch];
        toWorker = [[input fileHandleForWriting] retain];
        [fromWorker readInBackgroundAndNotify];
        [self setStatus:J("準備しています…（検索語は入力できます）") busy:YES];
    NS_HANDLER
        [self setStatus:[NSString stringWithFormat:J("ワーカーを起動できません: %@"),
                         [localException reason]] busy:NO];
    NS_ENDHANDLER
}

- (void)workerEnded:(NSNotification *)note
{
    if (quitting) return;
    [toWorker release];
    toWorker = nil;
    [self setStatus:J("ワーカーが終了しました。アプリを起動し直してください") busy:NO];
}

- (void)workerOutput:(NSNotification *)note
{
    NSData *data = [[note userInfo] objectForKey:NSFileHandleNotificationDataItem];
    if ([data length] == 0) return;     /* 終了 */
    [buffer appendData:data];

    /* 改行まで届いた行だけを処理する（UTF-8の途中で切らないため） */
    const char *bytes = [buffer bytes];
    unsigned i, start = 0, length = [buffer length];
    NSMutableArray *lines = [NSMutableArray array];
    for (i = 0; i < length; i++) {
        if (bytes[i] != '\n') continue;
        NSString *line = [[NSString alloc] initWithData:[NSData dataWithBytes:bytes + start length:i - start]
                                               encoding:NSUTF8StringEncoding];
        if (line) [lines addObject:line];
        [line release];
        start = i + 1;
    }
    [buffer setData:[buffer subdataWithRange:NSMakeRange(start, length - start)]];
    for (i = 0; i < [lines count]; i++)
        [self handle:[[lines objectAtIndex:i] componentsSeparatedByString:@"\t"]];
    [fromWorker readInBackgroundAndNotify];
}

- (NSMutableDictionary *)itemWithID:(NSString *)videoID in:(NSArray *)list
{
    unsigned i;
    for (i = 0; i < [list count]; i++)
        if ([[[list objectAtIndex:i] objectForKey:@"id"] isEqualToString:videoID])
            return [list objectAtIndex:i];
    return nil;
}

- (void)handle:(NSArray *)f
{
    NSString *kind = [f objectAtIndex:0];
    unsigned n = [f count];
    NSString *current = [NSString stringWithFormat:@"%d", searchNumber];

    if ([kind isEqualToString:@"READY"]) {
        /* 準備中に検索やブックマークを選んでいれば、その処理がもう始まっている */
        if (n >= 3) {
            [partsVersion release];
            partsVersion = [[f objectAtIndex:1] copy];
            partsUpdated = [[f objectAtIndex:2] intValue] != 0;
        }
        if (readyNote) {
            if (!waitingURL) [self setStatus:readyNote busy:NO];
            [readyNote release];
            readyNote = nil;
        } else if (searchNumber == 0)
            [self setStatus:[history count] ? J("検索するか、タブから選んでください")
                                            : J("検索語を入力してください") busy:NO];
        if (autotest) {
            [searchField setStringValue:autotest];
            [self search:nil];
        }

    } else if ([kind isEqualToString:@"PREPARED"] && n >= 2) {
        if (autotest && !playingID) {
            [table selectRow:[items indexOfObjectIdenticalTo:[self itemWithID:[f objectAtIndex:1] in:items]]
                byExtendingSelection:NO];
            [self playSelected:nil];
        }

    } else if ([kind isEqualToString:@"ITEM"] && n >= 7) {
        if (![[f objectAtIndex:1] isEqualToString:current]) return;     /* 古い一覧の結果 */
        int sec = [[f objectAtIndex:3] intValue];
        NSString *length = sec > 0 ? [[self timeText:sec] stringByAppendingString:@"  "] : @"";
        [results addObject:[NSMutableDictionary dictionaryWithObjectsAndKeys:
            [f objectAtIndex:2], @"id",
            [f objectAtIndex:4], @"channelID",
            [f objectAtIndex:5], @"channel",
            [f objectAtIndex:6], @"title",
            [length stringByAppendingString:[f objectAtIndex:5]], @"detail", nil]];
        if (tab == TAB_RESULTS) [table reloadData];

    } else if ([kind isEqualToString:@"END"] && n >= 4) {
        if (![[f objectAtIndex:1] isEqualToString:current]) return;
        resultsMore = [[f objectAtIndex:3] intValue] != 0;
        [self updateBottomButton];
        if (waitingURL) return;         /* 再生の準備中の表示を消さない */
        [self setStatus:[NSString stringWithFormat:[results count] == 0 ? J("「%@」：見つかりませんでした")
                                                   : !resultsMore ? J("「%@」：これで全部です")
                                                   : J("「%@」：ダブルクリックかReturnで再生します"),
                         [openList objectForKey:@"title"]] busy:NO];
        /* 再生中や再生の準備中は、CPUを奪わないように先読みしない */
        if ([self isPlaying] || [results count] > LIST_PAGE) return;
        unsigned i;
        for (i = 0; i < [results count] && i < PREPARE_TOP; i++)
            [self send:@"PREPARE" with:[[results objectAtIndex:i] objectForKey:@"id"] and:nil];

    } else if ([kind isEqualToString:@"THUMB"] && n >= 3) {
        /* 同じ動画が複数のタブにあることもある */
        NSImage *image = [[NSImage alloc] initWithContentsOfFile:[f objectAtIndex:2]];
        [[self itemWithID:[f objectAtIndex:1] in:results] setValue:image forKey:@"image"];
        [[self itemWithID:[f objectAtIndex:1] in:watched] setValue:image forKey:@"image"];
        [[self itemWithID:[f objectAtIndex:1] in:entries] setValue:image forKey:@"image"];
        [image release];
        NSDictionary *item = [self itemWithID:[f objectAtIndex:1] in:items];
        if (item) [table setNeedsDisplayInRect:[table rectOfRow:[items indexOfObjectIdenticalTo:item]]];

    } else if ([kind isEqualToString:@"PLAYURL"] && n >= 4) {
        /* 画質を続けて切り替えたときは、最後に選んだものだけを開く */
        if (waitingURL && [[f objectAtIndex:1] isEqualToString:playingID] &&
            [[f objectAtIndex:2] isEqualToString:[self quality]]) {
            waitingURL = NO;
            [self openMovie:[f subarrayWithRange:NSMakeRange(3, n - 3)]];
        }

    } else if ([kind isEqualToString:@"ERROR"] && n >= 3) {
        NSString *target = [f objectAtIndex:1];
        if ([target isEqualToString:playingID]) waitingURL = NO;
        if ([target isEqualToString:current] || [target isEqualToString:playingID])
            [self setStatus:[f objectAtIndex:2] busy:NO];
        /* 通信の問題でなければ、YouTubeの仕様が変わったのかもしれない */
        if ([target isEqualToString:playingID] && !(n >= 4 && [[f objectAtIndex:3] isEqualToString:@"offline"]))
            [self suggestUpdate];

    } else if ([kind isEqualToString:@"UPDATE"] && n >= 3) {
        [self handleUpdate:f];
    }
}

/* ---- yt-dlp（YouTubeを読み取る部品）の更新 ---- */

/* 再生に失敗したとき、新しい版があるかを一度だけ静かに調べる */
- (void)suggestUpdate
{
    if (askedUpdate || updating) return;
    askedUpdate = YES;
    manualUpdate = NO;
    [self send:@"UPDATE" with:@"check" and:nil];
}

- (void)checkUpdate:(id)sender
{
    manualUpdate = YES;
    [self setStatus:J("新しい部品があるか調べています…") busy:YES];
    [self send:@"UPDATE" with:@"check" and:nil];
}

- (void)revertUpdate:(id)sender
{
    /* 使用中の部品を消すので、先に再生を止めておく */
    waitingURL = NO;
    [self closeMovie];
    [self send:@"REVERT" with:nil and:nil];
}

/* 切り替えた版を使うため、ワーカーを起動し直す。再生中の動画はワーカーが中継しているので、
 * 再生中なら次に起動したときに切り替わる */
- (void)restartWorkerWithNote:(NSString *)note later:(NSString *)later
{
    if (player || waitingURL) {
        [self setStatus:later busy:NO];
        return;
    }
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc removeObserver:self name:NSFileHandleReadCompletionNotification object:fromWorker];
    [nc removeObserver:self name:NSTaskDidTerminateNotification object:worker];
    [self send:@"QUIT" with:nil and:nil];
    [toWorker closeFile];
    [toWorker release];
    toWorker = nil;
    [fromWorker release];
    fromWorker = nil;
    [worker release];
    worker = nil;
    [buffer setLength:0];
    resultsMore = NO;                   /* 一覧の続きは、前のワーカーが覚えていた */
    [self updateBottomButton];
    [readyNote release];
    readyNote = [note copy];
    [self startWorker];
}

- (void)askUpdate:(NSString *)version
{
    [self leaveFullScreen:nil];
    int answer = NSRunAlertPanel(J("YouTubeを読み取る部品を更新しますか？"),
        manualUpdate ? J("新しい版（yt-dlp %@）があります。約3MBを受け取り、動くことを確かめてから切り替えます。数分かかります。")
                     : J("YouTubeの仕様が変わったために、再生できなかったのかもしれません。新しい版（yt-dlp %@）があります。約3MBを受け取り、動くことを確かめてから切り替えます。数分かかります。"),
        J("更新"), J("あとで"), nil, version);
    if (answer != NSAlertDefaultReturn) {
        if (manualUpdate) [self setStatus:@"" busy:NO];
        return;
    }
    updating = YES;
    [self setStatus:J("更新を始めています…") busy:YES];
    [self send:@"UPDATE" with:@"install" and:nil];
}

- (void)handleUpdate:(NSArray *)f
{
    NSString *kind = [f objectAtIndex:1], *text = [f objectAtIndex:2];
    if ([kind isEqualToString:@"available"]) {
        /* 受信の処理を終えてから尋ねる */
        [self performSelector:@selector(askUpdate:) withObject:text afterDelay:0];
    } else if ([kind isEqualToString:@"progress"]) {
        if (!waitingURL) [self setStatus:text busy:YES];
    } else if ([kind isEqualToString:@"none"]) {
        if (updating || manualUpdate)
            [self setStatus:[NSString stringWithFormat:J("最新の版を使っています（yt-dlp %@）"), text] busy:NO];
        updating = NO;
    } else if ([kind isEqualToString:@"error"]) {
        if (updating || manualUpdate) [self setStatus:text busy:NO];
        updating = NO;
    } else if ([kind isEqualToString:@"done"]) {
        updating = NO;
        [self restartWorkerWithNote:J("更新しました。もう一度再生してみてください")
                              later:J("更新しました。次にPPCTubeを起動したときから使います")];
    } else if ([kind isEqualToString:@"reverted"]) {
        [self restartWorkerWithNote:J("内蔵の版に戻しました")
                              later:J("内蔵の版に戻しました")];
    }
}

/* 開発者とサイト、問い合わせのときに役立つyt-dlpの版を載せる */
- (void)showAbout:(id)sender
{
    NSString *site = @"https://oldmac.policy-log.jp/";
    NSMutableParagraphStyle *style = [[[NSMutableParagraphStyle alloc] init] autorelease];
    [style setAlignment:NSCenterTextAlignment];
    NSDictionary *plain = [NSDictionary dictionaryWithObjectsAndKeys:[NSFont systemFontOfSize:11], NSFontAttributeName,
        style, NSParagraphStyleAttributeName, nil];
    NSMutableDictionary *link = [NSMutableDictionary dictionaryWithDictionary:plain];
    [link setObject:[NSURL URLWithString:site] forKey:NSLinkAttributeName];
    [link setObject:[NSColor blueColor] forKey:NSForegroundColorAttributeName];
    [link setObject:[NSNumber numberWithInt:NSUnderlineStyleSingle] forKey:NSUnderlineStyleAttributeName];

    NSMutableAttributedString *credits = [[[NSMutableAttributedString alloc]
        initWithString:[J("開発者：watermark_hd") stringByAppendingString:@"\n"] attributes:plain] autorelease];
    [credits appendAttributedString:[[[NSAttributedString alloc] initWithString:site attributes:link] autorelease]];
    if (partsVersion)
        [credits appendAttributedString:[[[NSAttributedString alloc]
            initWithString:[@"\n\nyt-dlp " stringByAppendingString:partsVersion] attributes:plain] autorelease]];
    [NSApp orderFrontStandardAboutPanelWithOptions:[NSDictionary dictionaryWithObject:credits forKey:@"Credits"]];
}

/* ---- 操作 ---- */

- (void)search:(id)sender
{
    /* 区切り文字と衝突するタブや改行は空白にする */
    NSMutableString *q = [NSMutableString stringWithString:[searchField stringValue]];
    [q replaceOccurrencesOfString:@"\t" withString:@" " options:0 range:NSMakeRange(0, [q length])];
    [q replaceOccurrencesOfString:@"\n" withString:@" " options:0 range:NSMakeRange(0, [q length])];
    NSString *query = [q stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
    if (![query length]) return;
    [searches removeObject:query];
    [searches insertObject:query atIndex:0];
    while ([searches count] > SEARCHES_MAX) [searches removeLastObject];
    [self saveLibrary];
    [self openEntry:[self entry:@"search" value:query title:query]];
}

- (NSDictionary *)entry:(NSString *)kind value:(NSString *)value title:(NSString *)title
{
    return [NSDictionary dictionaryWithObjectsAndKeys:kind, @"kind", value, @"value", title, @"title", nil];
}

/* 検索ワードかチャンネルの動画を「検索結果」タブに読み込む */
- (void)openEntry:(NSDictionary *)entry
{
    NSString *kind = [entry objectForKey:@"kind"], *value = [entry objectForKey:@"value"];
    [entry retain];
    [openList release];
    openList = entry;
    /* 検索欄には、開いている検索ワードを示す */
    [searchField setStringValue:[kind isEqualToString:@"search"] ? value : @""];
    searchNumber++;
    [results removeAllObjects];
    resultsMore = NO;
    [self showTab:TAB_RESULTS];
    resultsTop = 0;
    [table scrollRowToVisible:0];
    [self setStatus:[NSString stringWithFormat:J("「%@」を読み込んでいます…"), [entry objectForKey:@"title"]] busy:YES];
    [self send:@"LIST" with:[NSString stringWithFormat:@"%d", searchNumber]
           and:[NSString stringWithFormat:@"%@\t%@", kind, value]];
}

/* 「検索履歴」か「ブックマーク」の行を作り直す */
- (void)reloadEntries
{
    unsigned i;
    [entries removeAllObjects];
    if (tab == TAB_SEARCHES) {
        for (i = 0; i < [searches count]; i++) {
            NSString *query = [searches objectAtIndex:i];
            [entries addObject:[self entry:@"search" value:query title:query]];
        }
        return;
    }
    NSMutableArray *ids = [NSMutableArray array];
    for (i = 0; i < [bookmarks count]; i++) {
        NSDictionary *bookmark = [bookmarks objectAtIndex:i];
        [entries addObject:[NSMutableDictionary dictionaryWithDictionary:bookmark]];
        if ([bookmark objectForKey:@"id"]) [ids addObject:[bookmark objectForKey:@"id"]];
    }
    if ([ids count]) [self send:@"THUMBS" with:[ids componentsJoinedByString:@"\t"] and:nil];
}

- (void)showTab:(int)next
{
    if (tab == TAB_RESULTS && items) resultsTop = [table visibleRect].origin.y;
    tab = next;
    [tabs setSelectedSegment:tab];
    [table deselectAll:nil];
    if (tab == TAB_RESULTS) {
        items = results;
    } else if (tab == TAB_HISTORY) {
        items = watched;
        [watched removeAllObjects];
    } else {
        items = entries;
        [self reloadEntries];
    }
    [table setHint:tab == TAB_RESULTS ? (openList ? nil : J("検索すると、ここに動画が並びます"))
                 : tab == TAB_SEARCHES ? J("検索した言葉がここに残ります")
                 : tab == TAB_HISTORY ? J("再生した動画がここに残ります")
                 : J("動画を選んで「＋」を押すと、動画やチャンネルを登録できます")];
    [table reloadData];
    [table scrollPoint:NSMakePoint(0, tab == TAB_RESULTS ? resultsTop : 0)];
    if (tab == TAB_HISTORY) [self moreHistory];
    [self updateBottomButton];
}

- (void)chooseTab:(id)sender
{
    [self showTab:[tabs selectedSegment]];
    [window makeFirstResponder:table];
    if (waitingURL || (player && shownState != PLAYER_READY && shownState != PLAYER_ENDED)) return;
    if (tab == TAB_RESULTS && openList)
        [self setStatus:[NSString stringWithFormat:J("「%@」の動画"), [openList objectForKey:@"title"]] busy:NO];
    else if ([items count] == 0)
        [self setStatus:@"" busy:NO];
    else
        [self setStatus:tab == TAB_HISTORY ? J("ダブルクリックかReturnで再生します")
                                           : J("ダブルクリックかReturnで開きます") busy:NO];
}

/* 視聴履歴は手元のデータなので、ワーカーの準備を待たずに表示できる */
- (void)moreHistory
{
    NSMutableArray *ids = [NSMutableArray array];
    unsigned i, end = [watched count] + LIST_PAGE;
    for (i = [watched count]; i < end && i < [history count]; i++) {
        NSDictionary *item = [history objectAtIndex:i];
        [watched addObject:[NSMutableDictionary dictionaryWithDictionary:item]];
        [ids addObject:[item objectForKey:@"id"]];
    }
    [table reloadData];
    [self updateBottomButton];
    if ([ids count]) [self send:@"THUMBS" with:[ids componentsJoinedByString:@"\t"] and:nil];
}

- (BOOL)hasMore
{
    if (tab == TAB_RESULTS) return resultsMore;
    return tab == TAB_HISTORY && [watched count] < [history count];
}

- (void)more:(id)sender
{
    if (![self hasMore]) return;
    if (tab == TAB_HISTORY) {
        [self moreHistory];
        return;
    }
    resultsMore = NO;                   /* 届くまで二重に要求しない */
    [self updateBottomButton];
    [self setStatus:J("続きを読み込んでいます…") busy:YES];
    [self send:@"MORE" with:[NSString stringWithFormat:@"%d", searchNumber] and:nil];
}

/* 一覧の下のボタン。動画の一覧では「次の10件」、それ以外では「削除」 */
- (void)updateBottomButton
{
    BOOL removes = items == entries;
    [bottomButton setTitle:removes ? J("選択した項目を削除") : J("次の10件")];
    [bottomButton setEnabled:removes ? [table selectedRow] >= 0 : [self hasMore]];
}

- (void)pressBottomButton:(id)sender
{
    if (items == entries) [self removeSelected:sender];
    else [self more:sender];
}

- (void)tableViewSelectionDidChange:(NSNotification *)note
{
    [self updateBottomButton];
}

/* タブの幅を、文字の長さに応じて一覧の幅いっぱいに割り振る */
- (void)layoutTabs
{
    if (!tabs) return;                  /* 組み立ての途中 */
    NSDictionary *font = [NSDictionary dictionaryWithObject:[tabs font] forKey:NSFontAttributeName];
    float text[TAB_COUNT], rest = [tabs frame].size.width - TABS_EDGE;
    int i;
    for (i = 0; i < TAB_COUNT; i++) {
        text[i] = ceilf([[tabs labelForSegment:i] sizeWithAttributes:font].width);
        rest -= text[i];
    }
    for (i = 0; i < TAB_COUNT; i++) [tabs setWidth:floorf(text[i] + rest / TAB_COUNT) forSegment:i];
}

- (void)splitViewDidResizeSubviews:(NSNotification *)note
{
    [self layoutTabs];
}

/* ---- ブックマークと履歴の保存 ---- */

- (NSString *)libraryPath
{
    /* 開発用：試験のときに、本物のブックマークと履歴を使わないための置き場所 */
    NSString *test = [[NSUserDefaults standardUserDefaults] stringForKey:@"library"];
    if (test) return test;
    NSString *base = [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES) objectAtIndex:0];
    NSString *folder = [base stringByAppendingPathComponent:@"PPCTube"];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:base]) [fm createDirectoryAtPath:base attributes:nil];
    if (![fm fileExistsAtPath:folder]) [fm createDirectoryAtPath:folder attributes:nil];
    return [folder stringByAppendingPathComponent:@"library.plist"];
}

- (void)loadLibrary
{
    NSString *path = [self libraryPath];
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:path];
    /* 読めないファイルを空のデータで上書きしないよう、よけておく */
    if (!saved && [[NSFileManager defaultManager] fileExistsAtPath:path])
        [[NSFileManager defaultManager] movePath:path toPath:[path stringByAppendingFormat:@".broken-%d", (int)time(NULL)] handler:nil];
    bookmarks = [[NSMutableArray alloc] initWithArray:[saved objectForKey:@"favorites"]];
    searches = [[NSMutableArray alloc] initWithArray:[saved objectForKey:@"searches"]];
    history = [[NSMutableArray alloc] initWithArray:[saved objectForKey:@"history"]];
    /* 以前の版で登録した検索ワードは、検索履歴に移す */
    unsigned i;
    for (i = 0; i < [bookmarks count]; ) {
        NSDictionary *old = [[[bookmarks objectAtIndex:i] retain] autorelease];
        if (![[old objectForKey:@"kind"] isEqualToString:@"search"]) { i++; continue; }
        if (![searches containsObject:[old objectForKey:@"value"]]) [searches addObject:[old objectForKey:@"value"]];
        [bookmarks removeObjectAtIndex:i];
    }
}

- (void)saveLibrary
{
    NSDictionary *data = [NSDictionary dictionaryWithObjectsAndKeys:
        bookmarks, @"favorites", searches, @"searches", history, @"history", nil];
    if (![data writeToFile:[self libraryPath] atomically:YES])
        [self setStatus:J("ブックマークと履歴を保存できませんでした") busy:NO];
}

- (void)addHistory:(NSDictionary *)item
{
    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:item];
    unsigned i;
    [entry removeObjectForKey:@"image"];        /* 画像は保存できないので、キャッシュから読み直す */
    [entry removeObjectForKey:@"kind"];         /* ブックマークから再生したとき */
    [entry removeObjectForKey:@"value"];
    [entry setObject:[NSDate date] forKey:@"date"];
    for (i = [history count]; i > 0; i--)
        if ([[[history objectAtIndex:i - 1] objectForKey:@"id"] isEqualToString:[item objectForKey:@"id"]])
            [history removeObjectAtIndex:i - 1];
    [history insertObject:entry atIndex:0];
    while ([history count] > HISTORY_MAX) [history removeLastObject];
    [self saveLibrary];
}

- (void)clearSearches:(id)sender
{
    if (NSRunAlertPanel(J("検索履歴をすべて消去しますか？"), J("この操作は取り消せません。"),
                        J("キャンセル"), J("消去"), nil) != NSAlertAlternateReturn) return;
    [searches removeAllObjects];
    [self saveLibrary];
    if (tab == TAB_SEARCHES) [self showTab:tab];
}

- (void)clearHistory:(id)sender
{
    if (NSRunAlertPanel(J("視聴履歴をすべて消去しますか？"), J("この操作は取り消せません。ブックマークは残ります。"),
                        J("キャンセル"), J("消去"), nil) != NSAlertAlternateReturn) return;
    [history removeAllObjects];
    [self saveLibrary];
    if (tab == TAB_HISTORY) [self showTab:tab];
}

- (NSDictionary *)bookmarkOfKind:(NSString *)kind value:(NSString *)value
{
    unsigned i;
    for (i = 0; i < [bookmarks count]; i++) {
        NSDictionary *bookmark = [bookmarks objectAtIndex:i];
        if ([[bookmark objectForKey:@"kind"] isEqualToString:kind] &&
            [[bookmark objectForKey:@"value"] isEqualToString:value]) return bookmark;
    }
    return nil;
}

- (void)addBookmark:(NSDictionary *)entry
{
    if ([self bookmarkOfKind:[entry objectForKey:@"kind"] value:[entry objectForKey:@"value"]]) return;
    [bookmarks insertObject:entry atIndex:0];
    [self saveLibrary];
    if (tab == TAB_BOOKMARKS) [self showTab:tab];
    [self setStatus:[NSString stringWithFormat:J("「%@」をブックマークに追加しました"), [entry objectForKey:@"title"]] busy:NO];
}

- (NSDictionary *)selectedRowItem
{
    int row = [table selectedRow];
    return row >= 0 && row < (int)[items count] ? [items objectAtIndex:row] : nil;
}

/* 選択中の動画。検索ワードやチャンネルを選んでいるときはnil */
- (NSDictionary *)selectedItem
{
    NSDictionary *item = [self selectedRowItem];
    return [item objectForKey:@"id"] ? item : nil;
}

- (void)addVideo:(id)sender
{
    NSDictionary *item = [self selectedItem];
    if (!item) return;
    NSMutableDictionary *entry = [NSMutableDictionary dictionaryWithDictionary:item];
    [entry removeObjectForKey:@"image"];        /* 画像は保存できない */
    [entry removeObjectForKey:@"date"];
    [entry setObject:@"video" forKey:@"kind"];
    [entry setObject:[item objectForKey:@"id"] forKey:@"value"];
    [self addBookmark:entry];
}

- (void)addChannel:(id)sender
{
    NSDictionary *item = [self selectedItem];
    if ([[item objectForKey:@"channelID"] length])
        [self addBookmark:[self entry:@"channel" value:[item objectForKey:@"channelID"] title:[item objectForKey:@"channel"]]];
}

/* 削除の対象。タブで選択中の行か、「検索結果」に開いているブックマーク */
- (NSDictionary *)itemToRemove
{
    if (tab != TAB_RESULTS) return [self selectedRowItem];
    return [self bookmarkOfKind:[openList objectForKey:@"kind"] value:[openList objectForKey:@"value"]];
}

- (void)removeSelected:(id)sender
{
    /* 「検索結果」でDeleteキーを押しただけでブックマークが消えないようにする */
    if (sender == table && tab == TAB_RESULTS) return;
    NSDictionary *item = [[[self itemToRemove] retain] autorelease];
    int row = [table selectedRow];
    unsigned i;
    if (!item) return;
    if (tab == TAB_HISTORY) {
        for (i = [history count]; i > 0; i--)
            if ([[[history objectAtIndex:i - 1] objectForKey:@"id"] isEqualToString:[item objectForKey:@"id"]])
                [history removeObjectAtIndex:i - 1];
        [watched removeObjectIdenticalTo:item];
        [table reloadData];
    } else {
        NSString *kind = [item objectForKey:@"kind"], *value = [item objectForKey:@"value"];
        NSDictionary *bookmark = [self bookmarkOfKind:kind value:value];
        if (bookmark) [bookmarks removeObjectIdenticalTo:bookmark];
        if (tab == TAB_SEARCHES) [searches removeObject:value];
        if (items == entries) {
            [self reloadEntries];
            [table reloadData];
        }
    }
    [self saveLibrary];
    /* 続けて消せるように、次の行を選んでおく */
    if (tab != TAB_RESULTS) {
        if (row >= (int)[items count]) row = [items count] - 1;
        if (row >= 0) [table selectRow:row byExtendingSelection:NO];
        else [table deselectAll:nil];
    }
    [self updateBottomButton];
    [self setStatus:[NSString stringWithFormat:J("「%@」を削除しました"), [item objectForKey:@"title"]] busy:NO];
}

/* 長い題名でメニューが横に広がりすぎないようにする */
- (NSString *)shorten:(NSString *)text
{
    return [text length] > 24 ? [[text substringToIndex:23] stringByAppendingString:J("…")] : text;
}

/* 今できる操作だけを選べるようにし、対象の名前を項目名に出す */
- (BOOL)validateMenuItem:(NSMenuItem *)item
{
    SEL action = [item action];
    if (action == @selector(addVideo:)) {
        NSDictionary *video = [self selectedItem];
        return video && ![self bookmarkOfKind:@"video" value:[video objectForKey:@"id"]];
    }
    if (action == @selector(addChannel:)) {
        NSDictionary *video = [self selectedItem];
        NSString *channel = [video objectForKey:@"channelID"];
        BOOL can = [channel length] && ![self bookmarkOfKind:@"channel" value:channel];
        [item setTitle:can ? [NSString stringWithFormat:J("チャンネル「%@」をブックマーク"), [self shorten:[video objectForKey:@"channel"]]]
                           : J("このチャンネルをブックマーク")];
        return can;
    }
    if (action == @selector(removeSelected:)) {
        NSDictionary *target = [self itemToRemove];
        [item setTitle:!target ? J("選択した項目を削除")
            : [NSString stringWithFormat:tab == TAB_RESULTS ? J("「%@」をブックマークから外す") : J("「%@」を削除"),
               [self shorten:[target objectForKey:@"title"]]]];
        return target != nil;
    }
    if (action == @selector(checkUpdate:)) return partsVersion && !updating;
    if (action == @selector(revertUpdate:)) return partsUpdated && !updating;
    if (action == @selector(clearSearches:)) return [searches count] > 0;
    if (action == @selector(clearHistory:)) return [history count] > 0;
    if (action == @selector(more:)) return [self hasMore];
    if (action == @selector(openSelected:)) return [self selectedRowItem] != nil;
    if (action == @selector(togglePlay:) || action == @selector(toggleFullScreen:)) return player != NULL;
    return YES;
}

- (void)focusSearch:(id)sender
{
    [window makeFirstResponder:searchField];
}

- (void)closeMovie
{
    [playTimer invalidate];
    playTimer = nil;
    [self stopAudio];
    [movieView clear];
    player_close(player);
    player = NULL;
    shownState = 0;
    [self updateControls];
}

/* 選択中の行を開く。動画なら再生し、検索ワードやチャンネルなら動画の一覧を出す */
- (void)openSelected:(id)sender
{
    if (items == entries && ![self selectedItem]) {
        NSDictionary *entry = [[[self selectedRowItem] retain] autorelease];
        if (!entry) return;
        [self openEntry:entry];
        [window makeFirstResponder:table];
    } else {
        [self playSelected:sender];
    }
}

- (void)playSelected:(id)sender
{
    NSDictionary *item = [[[self selectedItem] retain] autorelease];
    if (!item) return;
    [self closeMovie];
    [clicked release];
    clicked = [[NSDate alloc] init];
    [playingID release];
    playingID = [[item objectForKey:@"id"] copy];
    [window setTitle:[item objectForKey:@"title"]];
    resumeAt = 0;
    resumePaused = NO;
    [self addHistory:item];
    [self requestPlay];
}

- (NSString *)quality
{
    return [NSString stringWithFormat:@"%d", [[qualityMenu selectedItem] tag]];
}

/* 選んだ画質が動画になく、低い画質で再生するときの案内。なければnil */
- (NSString *)qualityNote:(NSURL *)url
{
    /* URLの形は「動画ID.形式の番号.mp4」 */
    int format = [[[[url path] stringByDeletingPathExtension] pathExtension] intValue];
    int actual = format == 136 ? 720 : format == 135 ? 480 : format == 133 ? 240 : 360;
    if (actual >= [[self quality] intValue]) return nil;
    return [NSString stringWithFormat:J("この動画には%@pがないため、%dpで再生しています"), [self quality], actual];
}

- (void)requestPlay
{
    [self setStatus:J("動画を準備しています…（20秒ほど、初回は2分ほどかかることがあります）") busy:YES];
    waitingURL = YES;
    [self send:@"PLAY" with:playingID and:[self quality]];
}

/* 再生中なら、同じ位置から選んだ画質で開き直す */
- (void)changeQuality:(id)sender
{
    if ([[self quality] isEqualToString:currentQuality]) return;
    [currentQuality release];
    currentQuality = [[self quality] copy];
    [[NSUserDefaults standardUserDefaults] setObject:[self quality] forKey:@"quality"];
    if (!playingID || (!player && !waitingURL)) return;
    if (player) {
        resumeAt = player_state(player) == PLAYER_ENDED ? 0 : player_position(player);
        resumePaused = player_paused(player);
        [self closeMovie];
    }
    [self requestPlay];
}

/* urlsは映像（または一体型）のURLと、別にある場合は音声のURL */
- (void)openMovie:(NSArray *)urls
{
    NSURL *url = [NSURL URLWithString:[urls objectAtIndex:0]];
    NSURL *sound = [urls count] > 1 ? [NSURL URLWithString:[urls objectAtIndex:1]] : nil;
    [self closeMovie];
    player = player_open([[url port] intValue], [[[url path] substringFromIndex:1] UTF8String],
                         sound ? [[[sound path] substringFromIndex:1] UTF8String] : NULL, resumeAt);
    if (!player) {
        [self setStatus:J("再生を開始できませんでした（メモリ不足）") busy:NO];
        return;
    }
    if (resumePaused) player_set_paused(player, 1);
    [playNote release];
    playNote = [[self qualityNote:url] retain];
    [self setStatus:J("読み込んでいます…") busy:YES];
    [[movieView window] makeFirstResponder:movieView];
    playTimer = [NSTimer timerWithTimeInterval:1.0 / 60 target:self
                    selector:@selector(tick:) userInfo:nil repeats:YES];
    [[NSRunLoop currentRunLoop] addTimer:playTimer forMode:NSDefaultRunLoopMode];
    /* メニューやスライダーを操作している間も映像を止めない */
    [[NSRunLoop currentRunLoop] addTimer:playTimer forMode:NSEventTrackingRunLoopMode];
}

- (void)startAudio
{
    int rate = player_sample_rate(player);
    if (audioRunning || rate <= 0) return;
    if (!audio) {
        ComponentDescription d = { kAudioUnitType_Output, kAudioUnitSubType_DefaultOutput,
                                   kAudioUnitManufacturer_Apple, 0, 0 };
        Component c = FindNextComponent(NULL, &d);
        AudioStreamBasicDescription f;
        AURenderCallbackStruct callback = { renderAudio, player };
        memset(&f, 0, sizeof f);
        f.mSampleRate = rate;
        f.mFormatID = kAudioFormatLinearPCM;
        f.mFormatFlags = kAudioFormatFlagsNativeFloatPacked;
        f.mBytesPerPacket = f.mBytesPerFrame = 8;
        f.mFramesPerPacket = 1;
        f.mChannelsPerFrame = 2;
        f.mBitsPerChannel = 32;
        if (!c || OpenAComponent(c, &audio) != noErr) { audio = NULL; return; }
        if (AudioUnitSetProperty(audio, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, sizeof f) != noErr ||
            AudioUnitSetProperty(audio, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback, sizeof callback) != noErr ||
            AudioUnitInitialize(audio) != noErr) {
            CloseComponent(audio);
            audio = NULL;
            [self setStatus:J("音声を出力できません") busy:NO];
            return;
        }
        [self changeVolume:nil];
    }
    audioRunning = AudioOutputUnitStart(audio) == noErr;
}

- (void)stopAudio
{
    if (!audio) return;
    if (audioRunning) AudioOutputUnitStop(audio);
    AudioUnitUninitialize(audio);
    CloseComponent(audio);
    audio = NULL;
    audioRunning = NO;
}

- (void)changeVolume:(id)sender
{
    if (sender) [[NSUserDefaults standardUserDefaults] setFloat:[volumeBar floatValue] forKey:@"volume"];
    if (audio) AudioUnitSetParameter(audio, kHALOutputParam_Volume, kAudioUnitScope_Global, 0,
                                     [volumeBar floatValue], 0);
}

- (NSString *)timeText:(double)seconds
{
    int t = (int)seconds;
    return t >= 3600 ? [NSString stringWithFormat:@"%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60]
                     : [NSString stringWithFormat:@"%d:%02d", t / 60, t % 60];
}

- (void)updateControls
{
    double total = player ? player_duration(player) : 0;
    double t = player ? player_position(player) : 0;
    if (total > 0 && t > total) t = total;
    [playButton setTitle:[self isPlaying] ? J("一時停止") : J("再生")];
    [playButton setEnabled:player != NULL];
    [fullScreenButton setEnabled:player != NULL];
    [seekBar setEnabled:total > 0];
    [seekBar setMaxValue:total > 0 ? total : 1];
    /* つまみを動かしている間は、位置を上書きしない */
    if (![[[NSRunLoop currentRunLoop] currentMode] isEqualToString:NSEventTrackingRunLoopMode])
        [seekBar setDoubleValue:t];
    [timeLabel setStringValue:total > 0 ? [NSString stringWithFormat:@"%@ / %@",
        [self timeText:t], [self timeText:total]] : @""];
}

/* 1秒に60回呼ばれ、表示時刻が来たコマだけを描く */
- (void)tick:(NSTimer *)timer
{
    PlayerFrame frame;
    int state;
    if (player_next_frame(player, &frame)) {
        [movieView showFrame:&frame];
        player_release_frame(player);
    }
    if (++uiCount % 15) return;         /* 操作部の更新は1秒に4回で足りる */

    state = player_state(player);
    if (state == PLAYER_READY && player_buffering(player)) state = 100;
    if (state != shownState) {
        shownState = state;
        if (state == PLAYER_ERROR) {
            [self leaveFullScreen:nil];
            [self closeMovie];
            [self setStatus:J("動画を読み込めませんでした") busy:NO];
            [self suggestUpdate];
            return;
        } else if (state == PLAYER_ENDED) {
            [self stopAudio];
            [self setStatus:J("再生が終わりました") busy:NO];
        } else if (state == 100) {
            [self startAudio];
            [self setStatus:J("読み込んでいます…") busy:YES];
        } else if (state == PLAYER_READY) {
            if (!player_paused(player)) [self startAudio];
            [self setStatus:playNote ? playNote : J("スペースキー：一時停止　左右の矢印キー：10秒移動　F：全画面") busy:NO];
            if (autotest && !logTimer)
                logTimer = [NSTimer scheduledTimerWithTimeInterval:10 target:self
                    selector:@selector(logPosition:) userInfo:nil repeats:YES];
            if (autotest) [self logPosition:nil];
        }
    }
    /* 視聴中に画面が消えたり眠ったりしないようにする */
    if (uiCount % 1800 == 0 && [self isPlaying]) UpdateSystemActivity(UsrActivity);
    [self updateControls];
}

/* 開発用：クリックからの経過時間、再生位置、表示・飛ばしたコマ数、音の途切れを記録する
 * 使い方: defaults write local.ppctube autotest "検索語" してから起動 */
- (void)logPosition:(NSTimer *)timer
{
    int shown, dropped, underruns;
    FILE *fp;
    if (!player || !(fp = fopen("/tmp/ppctube-autotest.log", "a"))) return;
    player_stats(player, &shown, &dropped, &underruns);
    fprintf(fp, "%.1f\t%.1f\t%d\t%d\t%d\n", -[clicked timeIntervalSinceNow],
            player_position(player), shown, dropped, underruns);
    fclose(fp);
}

- (BOOL)isPlaying
{
    return player && !player_paused(player) && player_state(player) != PLAYER_ENDED;
}

- (void)togglePlay:(id)sender
{
    if (!player) return;
    if (player_state(player) == PLAYER_ENDED) {
        player_set_paused(player, 0);
        player_seek(player, 0);         /* 終わっていたら最初から */
    } else {
        player_set_paused(player, !player_paused(player));
        if (player_paused(player)) {
            if (audioRunning) AudioOutputUnitStop(audio);
            audioRunning = NO;
        } else {
            [self startAudio];
        }
    }
    [self updateControls];
}

- (void)seekTo:(double)seconds
{
    if (!player) return;
    player_seek(player, seconds);
    [self updateControls];
}

- (void)seek:(id)sender        { [self seekTo:[seekBar doubleValue]]; }
- (void)skipBack:(id)sender    { if (player) [self seekTo:player_position(player) - 10]; }
- (void)skipForward:(id)sender { if (player) [self seekTo:player_position(player) + 10]; }

/* ---- 全画面 ---- */

- (void)toggleFullScreen:(id)sender
{
    if (fullScreen) {
        [self leaveFullScreen:sender];
        return;
    }
    if (!player) return;
    NSScreen *screen = [window screen] ? [window screen] : [NSScreen mainScreen];
    NSRect frame = [screen frame];
    fullScreen = [[FullScreenWindow alloc] initWithContentRect:frame styleMask:NSBorderlessWindowMask
                                                       backing:NSBackingStoreBuffered defer:NO];
    [fullScreen setReleasedWhenClosed:NO];
    [fullScreen setBackgroundColor:[NSColor blackColor]];
    if (screen == [[NSScreen screens] objectAtIndex:0])
        SetSystemUIMode(kUIModeAllHidden, 0);       /* メニューバーとDockを隠す */
    movieFrame = [movieView frame];
    [movieView retain];
    [movieView removeFromSuperview];
    [movieView setFrame:NSMakeRect(0, 0, frame.size.width, frame.size.height)];
    [[fullScreen contentView] addSubview:movieView];
    [movieView release];
    [fullScreen setFrame:frame display:YES];
    [fullScreen makeKeyAndOrderFront:nil];
    [fullScreen makeFirstResponder:movieView];
    [[movieView openGLContext] update];
    [movieView setNeedsDisplay:YES];
    [NSCursor setHiddenUntilMouseMoves:YES];
}

- (void)leaveFullScreen:(id)sender
{
    if (!fullScreen) return;
    [movieView retain];
    [movieView removeFromSuperview];
    [movieView setFrame:movieFrame];
    [moviePane addSubview:movieView];
    [movieView release];
    [fullScreen orderOut:nil];
    [fullScreen release];
    fullScreen = nil;
    SetSystemUIMode(kUIModeNormal, 0);
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:movieView];
    [[movieView openGLContext] update];
    [movieView setNeedsDisplay:YES];
}

/* ---- 一覧と映像の境目 ---- */

- (float)splitView:(NSSplitView *)view constrainMinCoordinate:(float)min ofSubviewAt:(int)offset
{
    return LIST_MIN;
}

- (float)splitView:(NSSplitView *)view constrainMaxCoordinate:(float)max ofSubviewAt:(int)offset
{
    return [view bounds].size.width - MOVIE_MIN;
}

/* 一覧は、最小の幅より左へ大きくドラッグすると隠れる */
- (BOOL)splitView:(NSSplitView *)view canCollapseSubview:(NSView *)subview
{
    return subview == listPane;
}

/* ウインドウの大きさを変えたときは、一覧の幅を保って映像側を伸び縮みさせる */
- (void)splitView:(NSSplitView *)view resizeSubviewsWithOldSize:(NSSize)old
{
    NSSize size = [view bounds].size;
    float bar = [view dividerThickness], list = [listPane frame].size.width;
    if ([view isSubviewCollapsed:listPane]) {
        [moviePane setFrame:NSMakeRect(bar, 0, size.width - bar, size.height)];
        return;
    }
    if (list > size.width - bar - MOVIE_MIN) list = size.width - bar - MOVIE_MIN;
    [listPane setFrame:NSMakeRect(0, 0, list, size.height)];
    [moviePane setFrame:NSMakeRect(list + bar, 0, size.width - bar - list, size.height)];
}

/* ---- 一覧 ---- */

- (float)tableView:(NSTableView *)tv heightOfRow:(int)row
{
    NSDictionary *item = row >= 0 && row < (int)[items count] ? [items objectAtIndex:row] : nil;
    if (!item || [item objectForKey:@"id"]) return ROW_HEIGHT;
    return [[item objectForKey:@"kind"] isEqualToString:@"channel"] ? CHANNEL_HEIGHT : WORD_HEIGHT;
}

- (int)numberOfRowsInTableView:(NSTableView *)tv
{
    return [items count];
}

- (id)tableView:(NSTableView *)tv objectValueForTableColumn:(NSTableColumn *)column row:(int)row
{
    return [items objectAtIndex:row];
}

/* ---- 画面の組み立て ---- */

- (NSMenuItem *)add:(NSString *)title action:(SEL)action key:(NSString *)key to:(NSMenu *)menu
{
    return (NSMenuItem *)[menu addItemWithTitle:title action:action keyEquivalent:key];
}

- (NSMenu *)submenu:(NSString *)title of:(NSMenu *)bar
{
    NSMenuItem *holder = [[[NSMenuItem alloc] initWithTitle:title action:nil keyEquivalent:@""] autorelease];
    NSMenu *menu = [[[NSMenu alloc] initWithTitle:title] autorelease];
    [holder setSubmenu:menu];
    [bar addItem:holder];
    return menu;
}

/* メニューバーと「＋」ボタンの両方で使う */
- (void)addLibraryItems:(NSMenu *)menu
{
    [[self add:J("この動画をブックマーク") action:@selector(addVideo:) key:@"" to:menu] setTarget:self];
    [[self add:J("このチャンネルをブックマーク") action:@selector(addChannel:) key:@"" to:menu] setTarget:self];
    [menu addItem:[NSMenuItem separatorItem]];
    [[self add:J("選択した項目を削除") action:@selector(removeSelected:) key:@"" to:menu] setTarget:self];
    [menu addItem:[NSMenuItem separatorItem]];
    [[self add:J("検索履歴をすべて消去…") action:@selector(clearSearches:) key:@"" to:menu] setTarget:self];
    [[self add:J("視聴履歴をすべて消去…") action:@selector(clearHistory:) key:@"" to:menu] setTarget:self];
}

- (void)buildMenu
{
    NSMenu *bar = [[[NSMenu alloc] initWithTitle:@""] autorelease];
    NSMenu *app = [self submenu:@"PPCTube" of:bar];
    [[self add:J("PPCTubeについて") action:@selector(showAbout:) key:@"" to:app] setTarget:self];
    [[self add:J("ライセンス") action:@selector(showLicenses:) key:@"" to:app] setTarget:self];
    [app addItem:[NSMenuItem separatorItem]];
    [[self add:J("YouTubeを読み取る部品を更新…") action:@selector(checkUpdate:) key:@"" to:app] setTarget:self];
    [[self add:J("内蔵の版に戻す") action:@selector(revertUpdate:) key:@"" to:app] setTarget:self];
    [app addItem:[NSMenuItem separatorItem]];
    [self add:J("PPCTubeを隠す") action:@selector(hide:) key:@"h" to:app];
    [self add:J("PPCTubeを終了") action:@selector(terminate:) key:@"q" to:app];
    NSMenu *edit = [self submenu:J("編集") of:bar];
    [self add:J("カット") action:@selector(cut:) key:@"x" to:edit];
    [self add:J("コピー") action:@selector(copy:) key:@"c" to:edit];
    [self add:J("ペースト") action:@selector(paste:) key:@"v" to:edit];
    [self add:J("すべてを選択") action:@selector(selectAll:) key:@"a" to:edit];
    NSMenu *play = [self submenu:J("操作") of:bar];
    [[self add:J("検索") action:@selector(focusSearch:) key:@"f" to:play] setTarget:self];
    [[self add:J("選択した項目を開く") action:@selector(openSelected:) key:@"o" to:play] setTarget:self];
    [[self add:J("再生／一時停止") action:@selector(togglePlay:) key:@"p" to:play] setTarget:self];
    [[self add:J("全画面") action:@selector(toggleFullScreen:) key:@"F" to:play] setTarget:self];
    [[self add:J("次の10件") action:@selector(more:) key:@"m" to:play] setTarget:self];
    [self addLibraryItems:[self submenu:J("ブックマーク") of:bar]];
    /* Tigerでは、nibなしの場合にアプリケーションメニューを明示する必要がある */
    if ([NSApp respondsToSelector:@selector(setAppleMenu:)])
        [NSApp performSelector:@selector(setAppleMenu:) withObject:app];
    [NSApp setMainMenu:bar];
}

- (void)buildWindow
{
    window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 980, 480)
        styleMask:NSTitledWindowMask | NSClosableWindowMask | NSMiniaturizableWindowMask | NSResizableWindowMask
        backing:NSBackingStoreBuffered defer:NO];
    [window setTitle:@"PPCTube"];
    [window setMinSize:NSMakeSize(720, 380)];
    [window setDelegate:self];
    NSView *root = [window contentView];
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    /* 左に一覧、右に映像。境目はドラッグで動かせる */
    float list = [defaults floatForKey:@"listWidth"], total = 980;
    if (list <= 0 || list > total - MOVIE_MIN - 20) list = 312;
    if (list < LIST_MIN) list = LIST_MIN;
    split = [[NSSplitView alloc] initWithFrame:NSMakeRect(0, 28, total, 452)];
    [split setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [split setVertical:YES];
    float bar = [split dividerThickness], right = total - list - bar;
    listPane = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, list, 452)];
    moviePane = [[NSView alloc] initWithFrame:NSMakeRect(list + bar, 0, right, 452)];
    [split addSubview:listPane];
    [split addSubview:moviePane];
    [split setDelegate:self];
    [root addSubview:split];

    searchField = [[NSSearchField alloc] initWithFrame:NSMakeRect(10, 422, list - 62, 22)];
    [searchField setAutoresizingMask:NSViewMinYMargin | NSViewWidthSizable];
    [[searchField cell] setSendsWholeSearchString:YES];     /* Returnを押したときだけ検索する */
    [searchField setTarget:self];
    [searchField setAction:@selector(search:)];
    [listPane addSubview:searchField];

    NSPopUpButton *plus = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(list - 50, 420, 51, 26) pullsDown:YES] autorelease];
    [plus setAutoresizingMask:NSViewMinYMargin | NSViewMinXMargin];
    [plus setToolTip:J("ブックマークへの追加と、履歴などの削除")];
    [plus addItemWithTitle:J("＋")];
    [self addLibraryItems:[plus menu]];
    [listPane addSubview:plus];

    /* 一覧を切り替えるタブ。最小の幅でも4つ収まるよう、小さい文字にする */
    const char *names[TAB_COUNT] = { "検索結果", "検索履歴", "視聴履歴", "ブックマーク" };
    int i;
    tabs = [[NSSegmentedControl alloc] initWithFrame:NSMakeRect(9, 391, list - 10, 24)];
    [tabs setAutoresizingMask:NSViewMinYMargin | NSViewWidthSizable];
    [[tabs cell] setControlSize:NSSmallControlSize];
    [tabs setFont:[NSFont systemFontOfSize:10]];
    [tabs setSegmentCount:TAB_COUNT];
    for (i = 0; i < TAB_COUNT; i++) [tabs setLabel:J(names[i]) forSegment:i];
    [tabs setTarget:self];
    [tabs setAction:@selector(chooseTab:)];
    [listPane addSubview:tabs];
    [self layoutTabs];

    bottomButton = [[NSButton alloc] initWithFrame:NSMakeRect(4, 0, list, 32)];
    [bottomButton setAutoresizingMask:NSViewMaxYMargin | NSViewWidthSizable];
    [bottomButton setBezelStyle:NSRoundedBezelStyle];
    [bottomButton setTarget:self];
    [bottomButton setAction:@selector(pressBottomButton:)];
    [listPane addSubview:bottomButton];

    NSScrollView *scroll = [[[NSScrollView alloc] initWithFrame:NSMakeRect(10, 34, list - 12, 352)] autorelease];
    [scroll setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [scroll setHasVerticalScroller:YES];
    [scroll setBorderType:NSBezelBorder];
    NSSize inside = [scroll contentSize];
    table = [[VideoTable alloc] initWithFrame:NSMakeRect(0, 0, inside.width, inside.height)];
    [table setAutoresizingMask:NSViewWidthSizable];
    [table setColumnAutoresizingStyle:NSTableViewLastColumnOnlyAutoresizingStyle];
    NSTableColumn *column = [[[NSTableColumn alloc] initWithIdentifier:@"video"] autorelease];
    [column setMinWidth:100];
    [column setMaxWidth:2000];
    [column setWidth:inside.width - [table intercellSpacing].width];
    [column setEditable:NO];
    [column setDataCell:[[[VideoCell alloc] init] autorelease]];
    [table addTableColumn:column];
    [table setHeaderView:nil];
    [table setRowHeight:ROW_HEIGHT];
    [table setDataSource:self];
    [table setDelegate:self];
    [table setTarget:self];
    [table setDoubleAction:@selector(openSelected:)];
    NSMenu *context = [[[NSMenu alloc] initWithTitle:@""] autorelease];
    [[self add:J("開く") action:@selector(openSelected:) key:@"" to:context] setTarget:self];
    [[self add:J("この動画をブックマーク") action:@selector(addVideo:) key:@"" to:context] setTarget:self];
    [[self add:J("このチャンネルをブックマーク") action:@selector(addChannel:) key:@"" to:context] setTarget:self];
    [[self add:J("選択した項目を削除") action:@selector(removeSelected:) key:@"" to:context] setTarget:self];
    [table setMenu:context];
    [scroll setDocumentView:table];
    [listPane addSubview:scroll];

    movieView = [[VideoView alloc] initWithFrame:NSMakeRect(2, 66, right - 12, 378)];
    [movieView setAutoresizingMask:NSViewWidthSizable | NSViewHeightSizable];
    [movieView setController:self];
    [moviePane addSubview:movieView];

    /* 上段：シークバーと時間 */
    seekBar = [[NSSlider alloc] initWithFrame:NSMakeRect(2, 38, right - 134, 21)];
    [seekBar setAutoresizingMask:NSViewWidthSizable];
    [seekBar setContinuous:NO];         /* つまみを離したときに移動する */
    [seekBar setTarget:self];
    [seekBar setAction:@selector(seek:)];
    [moviePane addSubview:seekBar];

    timeLabel = [[NSTextField alloc] initWithFrame:NSMakeRect(right - 128, 40, 118, 17)];
    [timeLabel setAutoresizingMask:NSViewMinXMargin];
    [timeLabel setAlignment:NSRightTextAlignment];
    [timeLabel setEditable:NO];
    [timeLabel setBordered:NO];
    [timeLabel setDrawsBackground:NO];
    [moviePane addSubview:timeLabel];

    /* 下段：再生、音量、画質、全画面 */
    playButton = [[NSButton alloc] initWithFrame:NSMakeRect(-4, 2, 96, 32)];
    [playButton setBezelStyle:NSRoundedBezelStyle];
    [playButton setTarget:self];
    [playButton setAction:@selector(togglePlay:)];
    [moviePane addSubview:playButton];

    volumeBar = [[NSSlider alloc] initWithFrame:NSMakeRect(96, 8, 90, 21)];
    [volumeBar setMaxValue:1];
    [volumeBar setFloatValue:[defaults objectForKey:@"volume"] ? [defaults floatForKey:@"volume"] : 1];
    [volumeBar setToolTip:J("音量")];
    [volumeBar setTarget:self];
    [volumeBar setAction:@selector(changeVolume:)];
    [moviePane addSubview:volumeBar];

    qualityMenu = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(right - 238, 5, 136, 26) pullsDown:NO];
    [qualityMenu setAutoresizingMask:NSViewMinXMargin];
    [qualityMenu addItemWithTitle:J("720p G5向け")];
    [[qualityMenu lastItem] setTag:720];
    [qualityMenu addItemWithTitle:J("480p 高画質")];
    [[qualityMenu lastItem] setTag:480];
    [qualityMenu addItemWithTitle:J("360p 標準")];
    [[qualityMenu lastItem] setTag:360];
    [qualityMenu addItemWithTitle:J("240p 省エネ")];
    [[qualityMenu lastItem] setTag:240];
    int saved = [qualityMenu indexOfItemWithTag:[[defaults objectForKey:@"quality"] intValue]];
    [qualityMenu selectItemAtIndex:saved >= 0 ? saved : [qualityMenu indexOfItemWithTag:360]];
    currentQuality = [[self quality] copy];
    [qualityMenu setTarget:self];
    [qualityMenu setAction:@selector(changeQuality:)];
    [moviePane addSubview:qualityMenu];

    fullScreenButton = [[NSButton alloc] initWithFrame:NSMakeRect(right - 100, 2, 96, 32)];
    [fullScreenButton setAutoresizingMask:NSViewMinXMargin];
    [fullScreenButton setBezelStyle:NSRoundedBezelStyle];
    [fullScreenButton setTitle:J("全画面")];
    [fullScreenButton setTarget:self];
    [fullScreenButton setAction:@selector(toggleFullScreen:)];
    [moviePane addSubview:fullScreenButton];
    [self updateControls];

    spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(10, 7, 16, 16)];
    [spinner setStyle:NSProgressIndicatorSpinningStyle];
    [spinner setControlSize:NSSmallControlSize];
    [spinner setDisplayedWhenStopped:NO];
    [root addSubview:spinner];

    status = [[NSTextField alloc] initWithFrame:NSMakeRect(32, 6, 938, 17)];
    [status setAutoresizingMask:NSViewWidthSizable];
    [status setEditable:NO];
    [status setBordered:NO];
    [status setDrawsBackground:NO];
    [root addSubview:status];

    [window center];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:searchField];
}

- (void)showLicenses:(id)sender
{
    [[NSWorkspace sharedWorkspace] openFile:[[[NSBundle mainBundle] resourcePath]
        stringByAppendingPathComponent:@"Licenses"]];
}

- (void)applicationDidFinishLaunching:(NSNotification *)note
{
    /* 映像の展開にAltiVecを使うため、G3では動かない */
    int altivec = 0;
    size_t size = sizeof altivec;
    if (sysctlbyname("hw.optional.altivec", &altivec, &size, NULL, 0) != 0 || !altivec) {
        NSRunAlertPanel(J("このMacでは動きません"), J("PPCTubeには、G4以降のプロセッサが必要です。"), J("終了"), nil, nil);
        [NSApp terminate:nil];
        return;
    }
    results = [[NSMutableArray alloc] init];
    watched = [[NSMutableArray alloc] init];
    entries = [[NSMutableArray alloc] init];
    buffer = [[NSMutableData alloc] init];
    autotest = [[[NSUserDefaults standardUserDefaults] stringForKey:@"autotest"] copy];
    [self loadLibrary];
    [self buildWindow];
    [self startWorker];
    [self showTab:[history count] ? TAB_HISTORY : TAB_RESULTS];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app
{
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)note
{
    quitting = YES;
    [self leaveFullScreen:nil];
    [self closeMovie];
    if (listPane && ![split isSubviewCollapsed:listPane])
        [[NSUserDefaults standardUserDefaults] setFloat:[listPane frame].size.width forKey:@"listWidth"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    [self send:@"QUIT" with:nil and:nil];
    [toWorker closeFile];
}

@end

int main(int argc, const char *argv[])
{
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    signal(SIGPIPE, SIG_IGN);       /* ワーカーが落ちてもアプリは落とさない */
    [NSApplication sharedApplication];
    AppController *controller = [[AppController alloc] init];
    [controller buildMenu];
    [NSApp setDelegate:controller];
    [NSApp run];
    [pool release];
    return 0;
}
