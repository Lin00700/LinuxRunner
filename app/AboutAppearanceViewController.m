//
//  ThemeViewController.m
//  iSH
//
//  Created by Charlie Melbye on 11/12/18.
//

#import "AboutAppearanceViewController.h"
#import "FontPickerViewController.h"
#import "TerminalView.h"
#import "ThemesViewController.h"
#import "UserPreferences.h"
#import "NSObject+SaneKVO.h"

@interface AboutAppearanceViewController ()
@property (strong, nonatomic) IBOutlet UISwitch *blinkCursor;
@property (strong, nonatomic) IBOutlet UISegmentedControl *cursorStyle;
@property (strong, nonatomic) IBOutlet UISwitch *hideStatusBar;
@end

char *previewString = "# cat /proc/ish/colors\r\n"
"\x1B[30m" "LinuxRunner" "\x1B[39m "
"\x1B[31m" "LinuxRunner" "\x1B[39m "
"\x1B[32m" "LinuxRunner" "\x1B[39m "
"\x1B[33m" "LinuxRunner" "\x1B[39m "
"\x1B[34m" "LinuxRunner" "\x1B[39m "
"\x1B[35m" "LinuxRunner" "\x1B[39m "
"\x1B[36m" "LinuxRunner" "\x1B[39m "
"\x1B[37m" "LinuxRunner" "\x1B[39m" "\r\n\x1B[7m"
"\x1B[40m" "LinuxRunner" "\x1B[39m "
"\x1B[41m" "LinuxRunner" "\x1B[39m "
"\x1B[42m" "LinuxRunner" "\x1B[39m "
"\x1B[43m" "LinuxRunner" "\x1B[39m "
"\x1B[44m" "LinuxRunner" "\x1B[39m "
"\x1B[45m" "LinuxRunner" "\x1B[39m "
"\x1B[46m" "LinuxRunner" "\x1B[39m "
"\x1B[47m" "LinuxRunner" "\x1B[39m" "\x1B[0m\x1B[1m\r\n"
"\x1B[90m" "LinuxRunner" "\x1B[39m "
"\x1B[91m" "LinuxRunner" "\x1B[39m "
"\x1B[92m" "LinuxRunner" "\x1B[39m "
"\x1B[93m" "LinuxRunner" "\x1B[39m "
"\x1B[94m" "LinuxRunner" "\x1B[39m "
"\x1B[95m" "LinuxRunner" "\x1B[39m "
"\x1B[96m" "LinuxRunner" "\x1B[39m "
"\x1B[97m" "LinuxRunner" "\x1B[39m" "\r\n\x1B[7m"
"\x1B[100m" "LinuxRunner" "\x1B[39m "
"\x1B[101m" "LinuxRunner" "\x1B[39m "
"\x1B[102m" "LinuxRunner" "\x1B[39m "
"\x1B[103m" "LinuxRunner" "\x1B[39m "
"\x1B[104m" "LinuxRunner" "\x1B[39m "
"\x1B[105m" "LinuxRunner" "\x1B[39m "
"\x1B[106m" "LinuxRunner" "\x1B[39m "
"\x1B[107m" "LinuxRunner" "\x1B[39m" "\x1B[0m\r\n"
"# ";

@implementation AboutAppearanceViewController {
    TerminalView *_terminalView;
    Terminal *_terminal;
    struct tty *_tty;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    [self updateTableAppearance];
    [UserPreferences.shared observe:@[@"theme", @"fontSize", @"fontFamily", @"colorScheme"]
                            options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateTableAppearance];
            [self.tableView reloadData];
        });
    }];
    
    [UserPreferences.shared observe:@[@"cursorStyle", @"blinkCursor", @"hideStatusBar"]
                            options:0 owner:self usingBlock:^(typeof(self) self) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateOtherControls];
        });
    }];
    [self updateOtherControls];
    
#if !ISH_LINUX
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"recovery"]) {
        _terminal = [Terminal createPseudoTerminal:&_tty];
        [_terminal sendOutput:previewString length:(int)strlen(previewString)];
    }
#endif
}

#pragma mark - Table view data source

enum {
    PreviewSection,
    MainSection,
    ColorSchemeSection,
    CursorSection,
    StatusBarSection,
    NumberOfSections,
};

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return NumberOfSections;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    switch (section) {
        case PreviewSection: return 2;
        case MainSection: return 3;
        case ColorSchemeSection: return 3;
        case CursorSection: return 2;
        case StatusBarSection: return 1;
        default: NSAssert(NO, @"unhandled section"); return 0;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    switch (section) {
        case PreviewSection: return @"Preview";
        case ColorSchemeSection: return @"配色方案";
        case CursorSection: return @"Cursor";
        case StatusBarSection: return @"状态栏";
        default: return nil;
    }
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    switch (section) {
        case PreviewSection: return @"更改预览使用的配色方案。";
        default: return nil;
    }
}

- (NSString *)reuseIdentifierForIndexPath:(NSIndexPath *)indexPath {
    switch (indexPath.section) {
        case PreviewSection: return @[@"Preview", @"配色方案预览"][indexPath.row];
        case MainSection: return @[@"主题名称", @"字体", @"字号"][indexPath.row];
        case ColorSchemeSection: return @"配色方案";
        case CursorSection: return @[@"光标样式", @"光标闪烁"][indexPath.row];
        case StatusBarSection: return @"状态栏";
        default: return nil;
    }
}

- (CGFloat)tableView:(UITableView *)tableView heightForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.section == PreviewSection && indexPath.row == 0) {
        // Try a best-effort guess as to how big the preview should be.
        return [@"\n\n\n\n\n\n" sizeWithAttributes:@{NSFontAttributeName: UserPreferences.shared.approximateFont}].height + 10;
    } else {
        return UITableViewAutomaticDimension;
    }
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:[self reuseIdentifierForIndexPath:indexPath] forIndexPath:indexPath];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    
    switch (indexPath.section) {
        case PreviewSection:
            switch (indexPath.row) {
                case 0:
                    _terminalView = [cell viewWithTag:1];
                    _terminalView.userInteractionEnabled = NO;
                    [self updatePreviewBackground];
                    _terminalView.terminal = _terminal;
                    break;
                case 1: {
                    UISegmentedControl *segmentedControl = [cell viewWithTag:1];
                    [segmentedControl addTarget:self action:@selector(changePreviewTheme:) forControlEvents:UIControlEventValueChanged];
                    [self changePreviewTheme:segmentedControl];
                    cell.selectionStyle = UITableViewCellSelectionStyleNone;
                    break;
                }
            }
            break;
            
        case MainSection:
            switch (indexPath.row) {
                case 0:
                    cell.detailTextLabel.text = UserPreferences.shared.theme.name;
                    break;
                case 1:
                    cell.detailTextLabel.text = UserPreferences.shared.fontFamilyUserFacingName;
                    cell.detailTextLabel.font = [UIFont fontWithDescriptor:UserPreferences.shared.approximateFont.fontDescriptor size:cell.detailTextLabel.font.pointSize];
                    break;
                case 2: {
                    UserPreferences *prefs = [UserPreferences shared];
                    UILabel *label = [cell viewWithTag:1];
                    UIStepper *stepper = [cell viewWithTag:2];
                    label.text = prefs.fontSize.stringValue;
                    stepper.value = prefs.fontSize.doubleValue;
                    cell.selectionStyle = UITableViewCellSelectionStyleNone;
                    break;
                }
            }
            break;
            
        case ColorSchemeSection:
            switch (indexPath.row) {
                case 0:
                    cell.textLabel.text = @"跟随系统";
                    break;
                case 1:
                    cell.textLabel.text = @"Light";
                    break;
                case 2:
                    cell.textLabel.text = @"Dark";
                    break;
            }
            cell.accessoryType = indexPath.row == UserPreferences.shared.colorScheme ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
            break;
            
        case CursorSection:
        case StatusBarSection:
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
            break;
    }
    
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    
    switch (indexPath.section) {
        case MainSection:
            switch (indexPath.row) {
                case 0: { // theme
                    ThemesViewController *themesViewController = [self.storyboard instantiateViewControllerWithIdentifier:@"Theme"];
                    [self.navigationController pushViewController:themesViewController animated:YES];
                    break;
                }
                case 1: // font family
                    [self selectFont:nil];
                    break;
            }
            break;
        case ColorSchemeSection:
            [UserPreferences.shared setColorScheme:indexPath.row];
    }
}

- (void)updateOtherControls {
    self.hideStatusBar.on = UserPreferences.shared.hideStatusBar;
    self.cursorStyle.selectedSegmentIndex = UserPreferences.shared.cursorStyle;
    self.blinkCursor.on = UserPreferences.shared.blinkCursor;
    [self setNeedsStatusBarAppearanceUpdate];
}

- (void)updateTableAppearance {
    if (@available(iOS 13, *)) {
        self.overrideUserInterfaceStyle = UserPreferences.shared.userInterfaceStyle;
        self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
        self.tableView.backgroundColor = UIColor.systemGroupedBackgroundColor;
    }
    [self updatePreviewBackground];
}

- (void)updatePreviewBackground {
    if (!_terminalView) {
        return;
    }
    Palette *palette = UserPreferences.shared.palette;
    if (_terminalView.overrideAppearance == OverrideAppearanceLight) {
        palette = UserPreferences.shared.theme.lightPalette;
    } else if (_terminalView.overrideAppearance == OverrideAppearanceDark) {
        palette = UserPreferences.shared.theme.darkPalette;
    }
    _terminalView.backgroundColor = [[UIColor alloc] ish_initWithHexString:palette.backgroundColor];
}

- (void)changePreviewTheme:(UISegmentedControl *)sender {
    _terminalView.overrideAppearance = sender.selectedSegmentIndex ? OverrideAppearanceDark : OverrideAppearanceLight;
    [self updatePreviewBackground];
}

- (void)selectFont:(id)sender {
    FontPickerViewController *fontPicker = [self.storyboard instantiateViewControllerWithIdentifier:@"FontPicker"];
    [self.navigationController pushViewController:fontPicker animated:YES];
}

- (IBAction)fontSizeChanged:(UIStepper *)sender {
    UserPreferences.shared.fontSize = @((int) sender.value);
}

- (IBAction)hideStatusBarChanged:(UISwitch *)sender {
    UserPreferences.shared.hideStatusBar = sender.on;
    [self setNeedsStatusBarAppearanceUpdate];
}

- (IBAction)cursorStyleChanged:(UISegmentedControl *)sender {
    [UserPreferences.shared setCursorStyle:sender.selectedSegmentIndex];
}

- (IBAction)blinkCursorChanged:(UISwitch *)sender {
    [UserPreferences.shared setBlinkCursor:sender.on];
}
@end
