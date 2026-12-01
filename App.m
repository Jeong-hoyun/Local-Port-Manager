#import <AppKit/AppKit.h>
#include <string.h>
#include <unistd.h>
#include "ports.h"

@interface PortManager : NSObject <NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) NSTableView *table;
@property(nonatomic, strong) NSTextField *status;
@property(nonatomic, strong) NSButton *terminateButton;
@property(nonatomic, strong) NSButton *detailsCopyButton;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) NSButton *autoRefreshButton;
@property(nonatomic, strong) NSTextField *addressValue;
@property(nonatomic, strong) NSTextField *pathValue;
@property(nonatomic, strong) NSSearchField *searchField;
@property(nonatomic, strong) NSSegmentedControl *protocolFilter;
@end

typedef NS_ENUM(NSUInteger, PortColumn) {
    PortColumnNumber,
    PortColumnProtocol,
    PortColumnPID,
    PortColumnCPU,
    PortColumnMemory,
    PortColumnAddress,
    PortColumnName
};

static BOOL matchesPort(const Port *first, const Port *second)
{
    return first->port == second->port && first->pid == second->pid
        && strcmp(first->protocol, second->protocol) == 0
        && strcmp(first->address, second->address) == 0;
}

@implementation PortManager {
    Snapshot _snapshot;
    NSArray<NSNumber *> *_visibleRows;
    NSString *_actionMessage;
    NSString *_selectedExecutable;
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

    self.window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 880, 520)
                                             styleMask:NSWindowStyleMaskTitled |
                                                       NSWindowStyleMaskClosable |
                                                       NSWindowStyleMaskMiniaturizable |
                                                       NSWindowStyleMaskResizable
                                               backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Local Port Manager";
    self.window.contentMinSize = NSMakeSize(735, 350);

    NSTextField *title = [NSTextField labelWithString:@"사용 중인 포트"];
    title.font = [NSFont systemFontOfSize:24 weight:NSFontWeightSemibold];

    NSButton *refreshButton = [NSButton buttonWithTitle:@"새로고침"
                                               target:self action:@selector(refreshNow:)];
    refreshButton.keyEquivalent = @"r";
    refreshButton.keyEquivalentModifierMask = NSEventModifierFlagCommand;
    self.terminateButton = [NSButton buttonWithTitle:@"프로세스 종료…"
                                               target:self action:@selector(confirmTermination:)];
    self.terminateButton.enabled = NO;
    self.detailsCopyButton = [NSButton buttonWithTitle:@"포트 정보 복사"
                                               target:self action:@selector(copyPortDetails:)];
    self.detailsCopyButton.enabled = NO;

    NSStackView *toolbar = [NSStackView stackViewWithViews:@[title, [NSView new],
                                                              refreshButton, self.detailsCopyButton, self.terminateButton]];
    toolbar.spacing = 10;
    toolbar.alignment = NSLayoutAttributeCenterY;

    self.searchField = [[NSSearchField alloc] init];
    self.searchField.placeholderString = @"포트, PID 또는 프로세스 이름";
    self.searchField.accessibilityLabel = @"포트, PID 또는 프로세스 이름 검색";
    self.searchField.delegate = self;
    self.protocolFilter = [NSSegmentedControl segmentedControlWithLabels:@[@"전체", @"TCP", @"UDP"]
        trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(filterChanged:)];
    self.protocolFilter.accessibilityLabel = @"프로토콜 필터";
    self.protocolFilter.selectedSegment = 0;
    self.autoRefreshButton = [NSButton checkboxWithTitle:@"자동 새로고침"
                                                   target:self action:@selector(autoRefreshChanged:)];
    self.autoRefreshButton.state = NSControlStateValueOn;
    [self.autoRefreshButton setContentHuggingPriority:NSLayoutPriorityDefaultHigh
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    [self.protocolFilter setContentHuggingPriority:NSLayoutPriorityDefaultHigh
                                     forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *filters = [NSStackView stackViewWithViews:@[
        self.searchField, self.protocolFilter, self.autoRefreshButton
    ]];
    filters.spacing = 10;
    filters.alignment = NSLayoutAttributeCenterY;

    self.table = [[NSTableView alloc] init];
    self.table.headerView = [[NSTableHeaderView alloc] init];
    self.table.dataSource = self;
    self.table.delegate = self;
    self.table.usesAlternatingRowBackgroundColors = YES;
    self.table.rowHeight = 25;
    self.table.allowsColumnReordering = NO;
    self.table.columnAutoresizingStyle = NSTableViewLastColumnOnlyAutoresizingStyle;
    NSArray<NSString *> *headers = @[@"포트", @"프로토콜", @"PID", @"CPU %", @"메모리 (MiB)", @"주소", @"프로세스"];
    CGFloat widths[] = {72, 84, 76, 80, 112, 122, 220};
    for (NSUInteger index = 0; index < headers.count; index++) {
        NSString *header = headers[index];
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:header];
        column.title = header;
        BOOL ascending = index != PortColumnCPU && index != PortColumnMemory;
        column.sortDescriptorPrototype = [NSSortDescriptor sortDescriptorWithKey:header
                                                                       ascending:ascending];
        column.width = widths[index];
        column.minWidth = index == PortColumnName ? 140 : widths[index];
        column.resizingMask = index == PortColumnName ? NSTableColumnAutoresizingMask : 0;
        [self.table addTableColumn:column];
    }

    NSScrollView *scroll = [[NSScrollView alloc] init];
    scroll.documentView = self.table;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;

    NSTextField *addressLabel = [NSTextField labelWithString:@"바인딩 주소"];
    NSTextField *pathLabel = [NSTextField labelWithString:@"실행 경로"];
    addressLabel.textColor = pathLabel.textColor = NSColor.secondaryLabelColor;
    self.addressValue = [NSTextField labelWithString:@"행을 선택하세요"];
    self.pathValue = [NSTextField labelWithString:@"—"];
    for (NSTextField *value in @[self.addressValue, self.pathValue]) {
        value.selectable = YES;
        value.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [value setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                        forOrientation:NSLayoutConstraintOrientationHorizontal];
    }

    NSGridView *details = [NSGridView gridViewWithViews:@[
        @[addressLabel, self.addressValue],
        @[pathLabel, self.pathValue]
    ]];
    details.columnSpacing = 12;
    details.rowSpacing = 5;
    [details columnAtIndex:1].xPlacement = NSGridCellPlacementFill;

    self.status = [NSTextField labelWithString:@"포트 목록을 불러오는 중…"];
    self.status.textColor = NSColor.secondaryLabelColor;
    self.status.lineBreakMode = NSLineBreakByTruncatingTail;

    NSView *content = self.window.contentView;
    NSDictionary *views = @{@"toolbar": toolbar, @"filters": filters, @"scroll": scroll, @"details": details, @"status": self.status};
    for (NSView *view in views.allValues) {
        view.translatesAutoresizingMaskIntoConstraints = NO;
        [content addSubview:view];
    }
    for (NSString *format in @[@"H:|-20-[toolbar]-20-|", @"H:|-20-[filters]-20-|", @"H:|-20-[scroll]-20-|",
                               @"H:|-20-[details]-20-|", @"H:|-20-[status]-20-|",
                               @"V:|-18-[toolbar]-12-[filters]-10-[scroll]-12-[details]-10-[status]-14-|"]) {
        [NSLayoutConstraint activateConstraints:
            [NSLayoutConstraint constraintsWithVisualFormat:format options:0 metrics:nil views:views]];
    }

    [self.window center];
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
    [self refreshNow:nil];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:2 target:self
                                                selector:@selector(refreshOnTimer:) userInfo:nil repeats:YES];
}

- (const Port *)portAtRow:(NSInteger)row
{
    if (row < 0 || (NSUInteger)row >= _visibleRows.count)
        return NULL;
    return &_snapshot.ports[_visibleRows[row].unsignedIntegerValue];
}

- (id)sortValueForPort:(const Port *)port column:(PortColumn)column
{
    const Process *process;
    switch (column) {
        case PortColumnNumber: return @(port->port);
        case PortColumnProtocol: return [NSString stringWithUTF8String:port->protocol];
        case PortColumnPID: return @(port->pid);
        case PortColumnCPU:
            process = find_process(&_snapshot, port->pid);
            return process && process->has_cpu_percent ? @(process->cpu_percent) : nil;
        case PortColumnMemory:
            process = find_process(&_snapshot, port->pid);
            return process && process->measured ? @(process->resident_bytes) : nil;
        case PortColumnAddress: return [NSString stringWithUTF8String:port->address];
        case PortColumnName: return [NSString stringWithUTF8String:port->name];
    }
    return nil;
}

- (void)sortRows:(NSMutableArray<NSNumber *> *)rows
{
    NSSortDescriptor *descriptor = self.table.sortDescriptors.firstObject;
    if (!descriptor)
        return;
    NSInteger column = [self.table columnWithIdentifier:descriptor.key];
    if (column < 0)
        return;

    NSMutableDictionary<NSNumber *, id> *values = [NSMutableDictionary dictionary];
    for (NSNumber *row in rows) {
        const Port *port = &_snapshot.ports[row.unsignedIntegerValue];
        values[row] = [self sortValueForPort:port column:(PortColumn)column];
    }

    [rows sortUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
        id first = values[a];
        id second = values[b];
        if (!first || !second)
            return first ? NSOrderedAscending : second ? NSOrderedDescending : [a compare:b];
        NSComparisonResult order = [first isKindOfClass:NSString.class]
            ? [first localizedStandardCompare:second] : [first compare:second];
        if (order == NSOrderedSame)
            return [a compare:b];
        return descriptor.ascending ? order : -order;
    }];
}

- (BOOL)rowsMatch:(NSArray<NSNumber *> *)rows previousSnapshot:(const Snapshot *)previous
{
    if (rows.count != _visibleRows.count)
        return NO;
    for (NSUInteger i = 0; i < rows.count; i++) {
        const Port *oldPort = &previous->ports[_visibleRows[i].unsignedIntegerValue];
        const Port *newPort = &_snapshot.ports[rows[i].unsignedIntegerValue];
        if (!matchesPort(oldPort, newPort) || strcmp(oldPort->name, newPort->name) != 0)
            return NO;
    }
    return YES;
}

- (void)reloadVisibleRowsWithSelection:(Port)selected identity:(struct proc_bsdinfo)identity
                     previousSnapshot:(const Snapshot *)previous
{
    NSString *query = [self.searchField.stringValue
        stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSInteger segment = self.protocolFilter.selectedSegment;
    const char *protocol = segment == 1 ? "TCP" : segment == 2 ? "UDP" : NULL;
    NSMutableArray<NSNumber *> *rows = [NSMutableArray array];
    NSNumber *selectedIndex = nil;

    for (size_t i = 0; i < _snapshot.port_count; i++) {
        const Port *port = &_snapshot.ports[i];
        if (protocol && strcmp(protocol, port->protocol) != 0)
            continue;
        if (query.length > 0) {
            NSString *number = [NSString stringWithFormat:@"%u", port->port];
            NSString *pid = [NSString stringWithFormat:@"%d", port->pid];
            NSString *name = [NSString stringWithUTF8String:port->name];
            if (![number containsString:query] && ![pid containsString:query]
                && !(name && [name localizedCaseInsensitiveContainsString:query]))
                continue;
        }
        if (selected.pid > 0 && matchesPort(port, &selected)) {
            const Process *process = find_process(&_snapshot, port->pid);
            if (process && process->identified && process->identity.pbi_start_tvsec == identity.pbi_start_tvsec
                && process->identity.pbi_start_tvusec == identity.pbi_start_tvusec)
                selectedIndex = @(i);
        }
        [rows addObject:@(i)];
    }
    [self sortRows:rows];
    NSUInteger selectedRow = selectedIndex ? [rows indexOfObject:selectedIndex] : NSNotFound;
    BOOL sameRows = [self rowsMatch:rows previousSnapshot:previous];
    _visibleRows = rows;
    if (!sameRows) {
        [self.table reloadData];
    } else if (previous != &_snapshot && rows.count > 0) {
        NSIndexSet *indices = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, rows.count)];
        NSIndexSet *metrics = [NSIndexSet indexSetWithIndexesInRange:
                              NSMakeRange(PortColumnCPU, PortColumnMemory - PortColumnCPU + 1)];
        [self.table reloadDataForRowIndexes:indices columnIndexes:metrics];
    }

    NSIndexSet *selection = selectedRow == NSNotFound ? [NSIndexSet indexSet]
        : [NSIndexSet indexSetWithIndex:selectedRow];
    if (![selection isEqualToIndexSet:self.table.selectedRowIndexes])
        [self.table selectRowIndexes:selection byExtendingSelection:NO];
    else
        [self updatePortDetails];
    [self updateStatus];
    [self updateTerminationButton];
}

- (void)filterChanged:(id)sender
{
    (void)sender;
    Port selected = {0};
    struct proc_bsdinfo identity = {0};
    [self captureSelection:&selected identity:&identity];
    [self reloadVisibleRowsWithSelection:selected identity:identity previousSnapshot:&_snapshot];
}

- (void)tableView:(NSTableView *)tableView sortDescriptorsDidChange:(NSArray<NSSortDescriptor *> *)oldDescriptors
{
    (void)oldDescriptors;
    [self filterChanged:tableView];
}

- (void)controlTextDidChange:(NSNotification *)notification
{
    [self filterChanged:notification.object];
}

- (void)captureSelection:(Port *)selected identity:(struct proc_bsdinfo *)identity
{
    const Port *port = [self portAtRow:self.table.selectedRow];
    if (!port)
        return;
    const Process *process = find_process(&_snapshot, port->pid);
    if (process && process->identified) {
        *selected = *port;
        *identity = process->identity;
    }
}

- (void)updateTerminationButton
{
    const Port *port = [self portAtRow:self.table.selectedRow];
    const Process *process = port ? find_process(&_snapshot, port->pid) : NULL;
    self.terminateButton.enabled = !_readFailed && !_terminationCheckAfter && process && process->identified
        && process->pid > 1 && process->pid != getpid() && process->identity.pbi_uid == geteuid();
}

- (void)refreshOnTimer:(NSTimer *)timer
{
    if (self.autoRefreshButton.state == NSControlStateValueOn || _terminationCheckAfter)
        [self refreshNow:timer];
}

- (void)autoRefreshChanged:(NSButton *)button
{
    [self updateStatus];
    if (button.state == NSControlStateValueOn)
        [self refreshNow:self.timer];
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
    [self captureSelection:&selected identity:&identity];
    _readFailed = !success;
    if (success) {
        _lastRefresh = [NSDate date];
        Snapshot previous = _snapshot;
        _snapshot = next;
        [self reloadVisibleRowsWithSelection:selected identity:identity previousSnapshot:&previous];
        release_snapshot(&previous);
    } else {
        [self updateStatus];
        [self updateTerminationButton];
    }
}

- (void)updateStatus
{
    if (_readFailed) {
        NSString *failure = _lastRefresh
            ? [NSString stringWithFormat:@"새로고침 실패 · 마지막 성공 %@",
               [NSDateFormatter localizedStringFromDate:_lastRefresh
                dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle]]
            : @"포트 목록을 불러오지 못했습니다. 새로고침을 눌러 다시 시도하세요.";
        self.status.stringValue = _actionMessage
            ? [NSString stringWithFormat:@"%@ · %@", _actionMessage, failure] : failure;
        return;
    }

    if (_actionMessage) {
        self.status.stringValue = _actionMessage;
    } else if (!_lastRefresh) {
        self.status.stringValue = @"포트 목록을 불러오는 중…";
    } else if (_visibleRows.count == 0) {
        self.status.stringValue = _snapshot.port_count
            ? @"검색 조건에 맞는 포트가 없습니다."
            : @"표시할 TCP 리스너 또는 UDP 포트가 없습니다.";
    } else {
        self.status.stringValue = [NSString stringWithFormat:@"%lu/%zu개 항목 · 마지막 갱신 %@ · %@",
            (unsigned long)_visibleRows.count, _snapshot.port_count,
            [NSDateFormatter localizedStringFromDate:_lastRefresh
             dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle],
            self.autoRefreshButton.state == NSControlStateValueOn
                ? @"2초마다 자동 새로고침" : @"자동 새로고침 일시정지"];
    }
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView
{
    (void)tableView;
    return (NSInteger)_visibleRows.count;
}

- (void)updatePortDetails
{
    const Port *port = [self portAtRow:self.table.selectedRow];
    self.detailsCopyButton.enabled = port != NULL;
    NSString *addressText = @"행을 선택하세요";
    NSString *pathText = @"—";
    _selectedExecutable = nil;

    if (port) {
        NSString *address = [NSString stringWithUTF8String:port->address];
        BOOL ipv6 = strchr(port->address, ':') != NULL;
        addressText = [NSString stringWithFormat:ipv6 ? @"[%@]:%u" : @"%@:%u",
                       address, port->port];

        char path[PROC_PIDPATHINFO_MAXSIZE];
        const Process *process = find_process(&_snapshot, port->pid);
        if (process_executable_path(process, path, sizeof(path)))
            _selectedExecutable = [[NSFileManager defaultManager]
                stringWithFileSystemRepresentation:path length:strlen(path)];
        pathText = _selectedExecutable ? _selectedExecutable : @"실행 경로를 확인할 수 없습니다.";
    }

    if (![self.addressValue.stringValue isEqualToString:addressText])
        self.addressValue.stringValue = addressText;
    if (![self.pathValue.stringValue isEqualToString:pathText])
        self.pathValue.stringValue = pathText;
    self.pathValue.toolTip = _selectedExecutable;
}

- (void)copyPortDetails:(id)sender
{
    (void)sender;
    const Port *port = [self portAtRow:self.table.selectedRow];
    if (!port)
        return;

    NSString *name = [NSString stringWithUTF8String:port->name];
    NSMutableString *text = [NSMutableString stringWithFormat:@"%s %@\n프로세스: %@ (PID %d)",
        port->protocol, self.addressValue.stringValue, name ? name : @"—", port->pid];
    if (_selectedExecutable)
        [text appendFormat:@"\n실행 경로: %@", _selectedExecutable];

    NSPasteboard *clipboard = NSPasteboard.generalPasteboard;
    [clipboard clearContents];
    BOOL copied = [clipboard setString:text forType:NSPasteboardTypeString];
    if (!_terminationCheckAfter) {
        self.status.stringValue = copied ? @"포트 정보를 복사했습니다."
                                        : @"포트 정보를 복사할 수 없습니다.";
    }
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification
{
    (void)notification;
    [self updatePortDetails];
    [self updateTerminationButton];
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row
{
    const Port *port = [self portAtRow:row];
    if (!port)
        return nil;
    const Process *process = find_process(&_snapshot, port->pid);
    NSUInteger index = [tableView.tableColumns indexOfObjectIdenticalTo:column];
    NSString *value = @"—";
    NSString *name;
    switch (index) {
        case PortColumnNumber: value = [NSString stringWithFormat:@"%u", port->port]; break;
        case PortColumnProtocol: value = [NSString stringWithUTF8String:port->protocol]; break;
        case PortColumnPID: value = [NSString stringWithFormat:@"%d", port->pid]; break;
        case PortColumnCPU:
            if (process && process->has_cpu_percent)
                value = [NSString stringWithFormat:@"%.1f", process->cpu_percent];
            break;
        case PortColumnMemory:
            if (process && process->measured)
                value = [NSString stringWithFormat:@"%.1f", (double)process->resident_bytes / (1024 * 1024)];
            break;
        case PortColumnAddress:
            value = [NSString stringWithUTF8String:port->address];
            break;
        case PortColumnName:
            name = [NSString stringWithUTF8String:port->name];
            if (name)
                value = name;
            break;
    }
    NSTextField *cell = [tableView makeViewWithIdentifier:column.identifier owner:self];
    if (!cell) {
        cell = [NSTextField labelWithString:@""];
        cell.identifier = column.identifier;
        cell.lineBreakMode = NSLineBreakByTruncatingTail;
        if (index < PortColumnAddress && index != PortColumnProtocol)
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
    const Port *selected = [self portAtRow:self.table.selectedRow];
    if (!self.terminateButton.enabled || !selected)
        return;

    Port port = *selected;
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
