// In-process InputMethodKit sessions for AppKit text clients.
#import <InputMethodKit/InputMethodKit.h>

@interface IMKServer ()
@property(nonatomic, copy) NSDictionary *inputModes;
@property(nonatomic) BOOL deadKey;
- (IMKInputController *)controllerForClient:(id)client;
@end

@implementation IMKServer {
    NSString *_name;
    NSString *_identifier;
    Class _controllerClass;
    Class _delegateClass;
    NSMutableArray *_sessions;
}

- (id)initWithName:(NSString *)name bundleIdentifier:(NSString *)identifier {
    NSBundle *bundle = [NSBundle mainBundle];
    if (identifier.length && ![identifier isEqualToString:bundle.bundleIdentifier])
        bundle = [NSBundle bundleWithIdentifier:identifier];
    NSDictionary *info = bundle.infoDictionary;
    NSString *controller = info[@"InputMethodServerControllerClass"];
    NSString *delegate = info[@"InputMethodServerDelegateClass"];
    if (![controller isKindOfClass:[NSString class]] ||
        (delegate && ![delegate isKindOfClass:[NSString class]])) return nil;
    Class delegateClass = delegate ? NSClassFromString(delegate) : Nil;
    if (delegate && !delegateClass) return nil;
    self = [self initWithName:name ?: info[@"InputMethodConnectionName"]
              controllerClass:NSClassFromString(controller) delegateClass:delegateClass];
    if (self) {
        _identifier = [bundle.bundleIdentifier copy];
        _inputModes = [info[@"ComponentInputModeDict"] copy];
    }
    return self;
}

- (id)initWithName:(NSString *)name controllerClass:(Class)controller delegateClass:(Class)delegate {
    if (![name isKindOfClass:[NSString class]] || !name.length ||
        ![controller isSubclassOfClass:[IMKInputController class]]) return nil;
    self = [super init];
    if (self) {
        _name = [name copy];
        _controllerClass = controller;
        _delegateClass = delegate;
        _sessions = [NSMutableArray array];
        NSBundle *bundle = [NSBundle bundleForClass:controller];
        _identifier = [bundle.bundleIdentifier copy];
        _inputModes = [bundle.infoDictionary[@"ComponentInputModeDict"] copy];
    }
    return self;
}

- (IMKInputController *)controllerForClient:(id)client {
    if (!client) return nil;
    @synchronized (self) {
        // Editors can compare equal while owning different selection and marked ranges.
        for (NSUInteger i = _sessions.count; i > 0; --i) {
            IMKInputController *session = _sessions[i - 1];
            id owner = session.client;
            if (owner == client) return session;
            if (!owner) [_sessions removeObjectAtIndex:i - 1];
        }
        id delegate = [[_delegateClass alloc] init];
        if (_delegateClass && !delegate) return nil;
        IMKInputController *session = [[_controllerClass alloc] initWithServer:self
            delegate:delegate client:client];
        if (session) [_sessions addObject:session];
        return session;
    }
}

- (NSString *)bundle { return _identifier; }
- (BOOL)paletteWillTerminate { return NO; }
- (BOOL)lastKeyEventWasDeadKey { return _deadKey; }
@end

@implementation IMKInputController {
    __weak IMKServer *_server;
    __weak id<IMKTextInput> _client;
    id _delegate;
    NSMutableDictionary *_values;
}

- (id)initWithServer:(id)server delegate:(id)delegate client:(id)client {
    self = [super init];
    if (self) {
        _server = server;
        _client = client;
        _delegate = delegate;
        _values = [NSMutableDictionary dictionary];
    }
    return self;
}

- (id)client { return _client; }
- (id)server { return _server; }
- (id)delegate { return _delegate; }
- (void)setDelegate:(id)delegate { _delegate = delegate; }

- (BOOL)handleEvent:(NSEvent *)event client:(id)sender {
    id client = sender ?: _client;
    if (!client || !event || event.type >= sizeof(NSUInteger) * 8 ||
        !([self recognizedEvents:client] & ((NSUInteger)1 << event.type))) return NO;
    if (event.type == NSEventTypeKeyDown) _server.deadKey = !event.characters.length;
    if ([_delegate respondsToSelector:_cmd]) return [_delegate handleEvent:event client:client];
    if (event.type != NSEventTypeKeyDown ||
        (event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagControl))) return NO;

    // Dispatch editing commands before text; a declined command belongs to the editor.
    NSString *text = event.characters;
    if (text.length == 1) {
        switch ([text characterAtIndex:0]) {
            case '\r': case '\n': case 3:
                return [self didCommandBySelector:@selector(insertNewline:) client:client];
            case '\b': case 127:
                return [self didCommandBySelector:@selector(deleteBackward:) client:client];
            case 27:
                return [self didCommandBySelector:@selector(cancelOperation:) client:client];
        }
    }
    return text.length && [self inputText:text key:event.keyCode
                                 modifiers:event.modifierFlags client:client];
}

- (BOOL)inputText:(NSString *)text key:(NSInteger)key modifiers:(NSUInteger)flags client:(id)sender {
    if ([_delegate respondsToSelector:_cmd])
        return [_delegate inputText:text key:key modifiers:flags client:sender];
    return [self inputText:text client:sender];
}

- (BOOL)inputText:(NSString *)text client:(id)sender {
    return [_delegate respondsToSelector:_cmd] && [_delegate inputText:text client:sender];
}

- (BOOL)didCommandBySelector:(SEL)command client:(id)sender {
    return [_delegate respondsToSelector:_cmd] && [_delegate didCommandBySelector:command client:sender];
}

- (NSAttributedString *)originalString:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) return [_delegate originalString:sender];
    id<IMKTextInput> client = sender ?: _client;
    if (![client respondsToSelector:@selector(markedRange)] ||
        ![client respondsToSelector:@selector(attributedSubstringFromRange:)]) return nil;
    NSRange range = client.markedRange;
    return range.location == NSNotFound || !range.length ? nil : [client attributedSubstringFromRange:range];
}

- (id)composedString:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) return [_delegate composedString:sender];
    return [self originalString:sender].string;
}

- (void)updateComposition {
    id<IMKTextInput> client = _client;
    id text = [self composedString:client];
    if (text) [client setMarkedText:text selectionRange:NSMakeRange([text length], 0)
                    replacementRange:NSMakeRange(NSNotFound, 0)];
}

- (void)cancelComposition {
    id<IMKTextInput> client = _client;
    if (![self didCommandBySelector:@selector(cancelOperation:) client:client])
        [client setMarkedText:@"" selectionRange:NSMakeRange(0, 0)
             replacementRange:NSMakeRange(NSNotFound, 0)];
}

- (void)commitComposition:(id)sender {
    id<IMKTextInput> client = sender ?: _client;
    if ([_delegate respondsToSelector:_cmd]) {
        [_delegate commitComposition:client];
        return;
    }
    // Let command-driven controllers flush their private transliteration buffer.
    if ([self didCommandBySelector:@selector(insertNewline:) client:client]) return;
    id text = [self composedString:client];
    if ([text length]) [client insertText:text replacementRange:NSMakeRange(NSNotFound, 0)];
}

- (void)activateServer:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) [_delegate activateServer:sender];
}
- (void)deactivateServer:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) [_delegate deactivateServer:sender];
    else [self commitComposition:sender];
}
- (id)valueForTag:(long)tag client:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) return [_delegate valueForTag:tag client:sender];
    return _values[@(tag)];
}
- (void)setValue:(id)value forTag:(long)tag client:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) [_delegate setValue:value forTag:tag client:sender];
    else if (value) _values[@(tag)] = value;
    else [_values removeObjectForKey:@(tag)];
}
- (NSDictionary *)modes:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) return [_delegate modes:sender];
    return _server.inputModes ?: @{};
}
- (NSUInteger)recognizedEvents:(id)sender {
    return [_delegate respondsToSelector:_cmd] ? [_delegate recognizedEvents:sender] : NSEventMaskKeyDown;
}
- (void)showPreferences:(id)sender {
    if ([_delegate respondsToSelector:_cmd]) [_delegate showPreferences:sender];
}
- (NSMenu *)menu { return [_delegate respondsToSelector:_cmd] ? [_delegate menu] : nil; }
- (NSArray *)candidates:(id)sender {
    return [_delegate respondsToSelector:_cmd] ? [_delegate candidates:sender] : nil;
}
- (BOOL)mouseDownOnCharacterIndex:(NSUInteger)index coordinate:(NSPoint)point
    withModifier:(NSUInteger)flags continueTracking:(BOOL *)tracking client:(id)sender {
    if (tracking) *tracking = NO;
    return [_delegate respondsToSelector:_cmd] && [_delegate mouseDownOnCharacterIndex:index
        coordinate:point withModifier:flags continueTracking:tracking client:sender];
}
- (BOOL)mouseUpOnCharacterIndex:(NSUInteger)index coordinate:(NSPoint)point
    withModifier:(NSUInteger)flags client:(id)sender {
    return [_delegate respondsToSelector:_cmd] && [_delegate mouseUpOnCharacterIndex:index
        coordinate:point withModifier:flags client:sender];
}
- (BOOL)mouseMovedOnCharacterIndex:(NSUInteger)index coordinate:(NSPoint)point
    withModifier:(NSUInteger)flags client:(id)sender {
    return [_delegate respondsToSelector:_cmd] && [_delegate mouseMovedOnCharacterIndex:index
        coordinate:point withModifier:flags client:sender];
}
@end
