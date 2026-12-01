#import <AppKit/AppKit.h>
#include <string.h>
#include <unistd.h>
#include "ports.h"

@interface PortManager : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTableView *table;
@property(nonatomic, strong) NSTextField *status;
@property(nonatomic, strong) NSButton *terminateButton;
@property(nonatomic, strong) NSTimer *timer;
@end

@implementation PortManager {
    Snapshot _snapshot;
    NSString *_actionMessage;
    BOOL _readFailed;
    BOOL _refreshInProgress;
    BOOL _refreshRequested;
    NSDate *_lastRefresh;
    Port _terminationPort;
    Process _terminationTarget;
    NSTimeInterval _terminationCheckAfter;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification
{
    (void)notification;
    NSMenu *menu = [[NSMenu alloc] init];
    NSMenuItem *appItem = [[NSMenuItem alloc] init];
    [menu addItem:appItem];
    appItem.submenu = [[NSMenu alloc] init];
    [appItem.submenu addItemWithTitle:@"Local Port Manager 종료"
                              action:@selector(terminate:) keyEquivalent:@"q"];
    NSApp.mainMenu = menu;

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 780, 500)
                                             styleMask:NSWindowStyleMaskTitled |
                                                       NSWindowStyleMaskClosable |
                                                       NSWindowStyleMaskMiniaturizable |
                                                       NSWindowStyleMaskResizable
                                               backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Local Port Manager";
    self.window.contentMinSize = NSMakeSize(630, 330);

    NSTextField *title = [NSTextField labelWithString:@"사용 중인 포트"];
    title.font = [NSFont systemFontOfSize:24 weight:NSFontWeightSemibold];

    NSButton *refreshButton = [NSButton buttonWithTitle:@"새로고침"
                                               target:self action:@selector(refreshNow:)];
    refreshButton.keyEquivalent = @"r";
    refreshButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    self.terminateButton = [NSButton buttonWithTitle:@"프로세스 종료…"
                                               target:self action:@selector(confirmTermination:)];
    self.terminateButton.enabled = NO;

    NSStackView *toolbar = [NSStackView stackViewWithViews:@[title, [NSView new],
                                                              refreshButton, self.terminateButton]];
    toolbar.spacing = 10;
    toolbar.alignment = NSLayoutAttributeCenterY;

    self.table = [[NSTableView alloc] init];
    self.table.headerView = [[NSTableHeaderView alloc] init];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.usesAlternatingRowBackgroundColors = YES;
    self.table.rowHeight = 25;
    self.table.allowsColumnReordering = NO;
    self.table.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    NSArray<NSString *> *headers = @[@"포트", @"프로토콜", @"PID", @"CPU %", @"메모리 (MiB)", @"프로세스"];
    CGFloat widths[] = {72, 84, 76, 80, 112, 280};
    for (NSUInteger index = 0; index < headers.count; index++) {
        NSString *header = headers[index];
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:header];
        column.title = header;
        column.width = widths[index];
        column.minWidth = index == 5 ? 140 : widths[index];
        column.resizingMask = index == 5 ? NSTableColumnAutoresizingMask : 0;
        [self.table addTableColumn:column];
    }

    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.documentView = self.table;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;

    self.status = [NSTextField labelWithString:@"포트 목록을 불러오는 중…"];
    self.status.textColor = NSColor.secondaryLabelColor;
    self.status.lineBreakMode = NSLineBreakByTruncatingTail;

    NSView *content = self.window.contentView;
    NSDictionary *views = @{@"toolbar": toolbar, @"scroll": scroll, @"status": self.status};
    for (NSView *view in views.allValues) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:view];
    }
    for (NSString *format in @[@"H:|-20-[toolbar]-20-|", @"H:|-20-[scroll]-20-|",
                               @"H:|-20-[status]-20-|", @"V:|-18-[toolbar]-14-[scroll]-12-[status]-14-|"]) {
        [NSLayoutConstraint activateConstraints:
            [NSLayoutConstraint constraintsWithVisualFormat:format options:0 metrics:nil views:views]];
    }

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self refreshNow:nil];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:2 target:self
                                                selector:@selector(refreshNow:) userInfo:nil repeats:YES];
}

- (void)updateTerminationButton
{
    NSInteger row = self.table.selectedRow;
    const Process *process = row >= 0 && (size_t)row < _snapshot.port_count
        ? find_process(&_snapshot, _snapshot.ports[row].pid) : NULL;
    self.terminateButton.enabled = !_readFailed && !_terminationCheckAfter && process && process->identified
        && process->pid > 1 && process->pid != getpid() && process->identity.pbi_uid == geteuid();
}

- (void)refreshNow:(id)sender
{
    if (sender != self.timer && !_terminationCheckAfter)
        _actionMessage = nil;

    if (_refreshInProgress) {
        if (sender != self.timer)
            _refreshRequested = YES;
        return;
    }
    _refreshInProgress = YES;
    NSTimeInterval startedAt = NSProcessInfo.processInfo.systemUptime;

    NSData *samples = [NSData dataWithBytes:_snapshot.processes
                                     length:_snapshot.process_count * sizeof(Process)];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        Snapshot previous = {.processes = (Process *)samples.bytes,
                             .process_count = samples.length / sizeof(Process)};
        Snapshot next = {0};
        BOOL success = collect_snapshot(&previous, &next);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self finishRefresh:next success:success startedAt:startedAt];
        });
    });
}

- (void)finishRefresh:(Snapshot)next success:(BOOL)success startedAt:(NSTimeInterval)startedAt
{
    _refreshInProgress = NO;
    if (_terminationCheckAfter && startedAt >= _terminationCheckAfter)
        [self reportTerminationInSnapshot:next success:success];
    [self applyRefresh:next success:success];
    if (_refreshRequested) {
        _refreshRequested = NO;
        [self refreshNow:self.timer];
    }
}

- (void)applyRefresh:(Snapshot)next success:(BOOL)success
{
    Port selected = {0};
    struct proc_bsdinfo identity = {0};
    NSInteger row = self.table.selectedRow;
    if (row >= 0 && (size_t)row < _snapshot.port_count) {
        selected = _snapshot.ports[row];
        const Process *process = find_process(&_snapshot, selected.pid);
        if (process && process->identified)
            identity = process->identity;
        else
            selected.pid = 0;
    }

    _readFailed = !success;
    if (_readFailed) {
        NSString *failure = _lastRefresh
            ? [NSString stringWithFormat:@"새로고침 실패 · 마지막 성공 %@",
               [NSDateFormatter localizedStringFromDate:_lastRefresh
                dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle]]
            : @"포트 목록을 불러오지 못했습니다. 새로고침을 눌러 다시 시도하세요.";
        self.status.stringValue = _actionMessage
            ? [NSString stringWithFormat:@"%@ · %@", _actionMessage, failure] : failure;
        [self updateTerminationButton];
        return;
    }

    _lastRefresh = [NSDate date];
    [self.table deselectAll:nil];
    release_snapshot(&_snapshot);
    _snapshot = next;
    [self.table reloadData];
    if (selected.pid > 0) {
        const Process *process = find_process(&_snapshot, selected.pid);
        if (process && process->identified && process->identity.pbi_start_tvsec == identity.pbi_start_tvsec
            && process->identity.pbi_start_tvusec == identity.pbi_start_tvusec) {
            for (size_t i = 0; i < _snapshot.port_count; i++) {
                Port port = _snapshot.ports[i];
                if (port.pid == selected.pid && port.port == selected.port
                    && strcmp(port.protocol, selected.protocol) == 0) {
                    [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:i] byExtendingSelection:NO];
                    break;
                }
            }
        }
    }

    self.status.stringValue = _actionMessage ? _actionMessage : (_snapshot.port_count
        ? [NSString stringWithFormat:@"%zu개 항목 · 마지막 갱신 %@ · 2초마다 자동 새로고침", _snapshot.port_count,
           [NSDateFormatter localizedStringFromDate:_lastRefresh
            dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle]]
        : @"표시할 TCP 리스너 또는 UDP 포트가 없습니다.");
    [self updateTerminationButton];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView
{
    (void)tableView;
    return (NSInteger)_snapshot.port_count;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification
{
    (void)notification;
    [self updateTerminationButton];
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row
{
    Port port = _snapshot.ports[row];
    const Process *process = find_process(&_snapshot, port.pid);
    NSUInteger index = [tableView.tableColumns indexOfObjectIdenticalTo:column];
    NSString *value = @"—";
    NSString *name;
    switch (index) {
        case 0: value = [NSString stringWithFormat:@"%u", port.port]; break;
        case 1: value = [NSString stringWithUTF8String:port.protocol]; break;
        case 2: value = [NSString stringWithFormat:@"%d", port.pid]; break;
        case 3:
            if (process && process->has_cpu_percent)
                value = [NSString stringWithFormat:@"%.1f", process->cpu_percent];
            break;
        case 4:
            if (process && process->measured)
                value = [NSString stringWithFormat:@"%.1f", (double)process->resident_bytes / (1024 * 1024)];
            break;
        case 5:
            name = [NSString stringWithUTF8String:port.name];
            if (name)
                value = name;
            break;
    }
    NSTextField *cell = [tableView makeViewWithIdentifier:column.identifier owner:self];
    if (!cell) {
        cell = [NSTextField labelWithString:@""];
        cell.identifier = column.identifier;
        cell.lineBreakMode = NSLineBreakByTruncatingTail;
        if (index != 1 && index != 5)
            cell.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightRegular];
    }
    cell.stringValue = value;
    return cell;
}

- (void)reportTerminationInSnapshot:(Snapshot)snapshot success:(BOOL)success
{
    _terminationCheckAfter = 0;
    NSString *result = @"조회 실패로 해제 여부를 확인할 수 없습니다.";
    if (success) {
        switch (port_occupancy(&snapshot, &_terminationPort, &_terminationTarget)) {
            case PORT_NOT_LISTED:
                result = @"포트 목록에서 해제됨을 확인했습니다.";
                break;
            case PORT_USED_BY_TARGET:
                result = [NSString stringWithFormat:@"기존 프로세스(PID %d)가 계속 사용 중입니다.",
                          _terminationTarget.pid];
                break;
            case PORT_USED_BY_OTHER:
                result = @"다른 프로세스가 사용 중입니다.";
                break;
            case PORT_OWNER_UNVERIFIED:
                result = @"사용 중이지만 프로세스의 동일 여부를 확인할 수 없습니다.";
                break;
        }
    }
    _actionMessage = [NSString stringWithFormat:@"%s %u · %@", _terminationPort.protocol,
                      _terminationPort.port, result];
}

- (void)confirmTermination:(id)sender
{
    (void)sender;
    NSInteger row = self.table.selectedRow;
    if (!self.terminateButton.enabled || row < 0 || (size_t)row >= _snapshot.port_count)
        return;

    Port port = _snapshot.ports[row];
    const Process *process = find_process(&_snapshot, port.pid);
    if (!process)
        return;
    Process target = *process;

    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleWarning;
    NSString *name = [NSString stringWithUTF8String:port.name];
    alert.messageText = [NSString stringWithFormat:@"%@ (PID %d) 프로세스를 종료할까요?",
                         name ? name : @"선택한", port.pid];
    alert.informativeText = @"이 프로세스가 사용 중인 모든 포트와 서비스에 영향을 줄 수 있습니다.";
    [alert addButtonWithTitle:@"취소"].keyEquivalent = @"\033";
    [alert addButtonWithTitle:@"종료"].hasDestructiveAction = YES;

    [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse response) {
        if (response != NSAlertSecondButtonReturn)
            return;
        char message[160];
        if (terminate_process(&target, target.pid, message, sizeof(message))) {
            self->_terminationPort = port;
            self->_terminationTarget = target;
            self->_terminationCheckAfter = NSProcessInfo.processInfo.systemUptime + 3;
            self->_actionMessage = [NSString stringWithFormat:@"%s %u · 종료 요청을 보냈습니다. 해제 여부 확인 중…",
                                    port.protocol, port.port];
        } else {
            self->_actionMessage = [NSString stringWithFormat:@"PID %d 종료 실패 · %s", target.pid, message];
        }
        self.status.stringValue = self->_actionMessage;
        [self updateTerminationButton];
        if (self->_refreshInProgress)
            self->_refreshRequested = YES;
        else
            [self refreshNow:self.timer];
    }];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender
{
    (void)sender;
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
    (void)notification;
    [self.timer invalidate];
    release_snapshot(&_snapshot);
}
@end

int main(void)
{
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyRegular];
        __attribute__((objc_precise_lifetime)) PortManager *delegate = [[PortManager alloc] init];
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
