#!/usr/bin/perl
# SigmaContribute - write, publish and edit community posts for ergoplatform.org
# from the Ergo wallet. Lives in a subdirectory of SigmaSwap and shares its config
# file, Python helper and virtualenv:   https://<host>/cgi-bin/sigmaswap/sigmacontribute/
#
# A post is a token the author mints in a transaction that spends and returns their
# contributor token (the site lists those ids in community/tokens.json). The website
# reads posts straight from the blockchain; nothing is uploaded to it. The rules are
# in the site repository (community/README.md) and in sigmaswap.py ("SigmaContribute").
#
#   Mosaik (inside the Ergo wallet)
#     GET  api.pl                                 -> start: wallet address, then what this address may do and its posts
#     POST api.pl?action=home                     -> the same, for the address just chosen
#     POST api.pl?action=form&k=post|profile[&e=<post id>]  -> the form (e = edit that post)
#     POST api.pl?action=text                     -> "I saved the text": refresh the text part of the form
#     POST api.pl?action=preview&k=...            -> check the input, show cost + Publish button
#     POST api.pl?action=status&n=<id>            -> what happened to the post
#   ErgoPay (EIP-20), fetched by the wallet at signing time
#     GET  api.pl?action=ergopay&n=<id>&addr=<address>
#   Browser page (index.html / app.js), POST FormData. A phone's one-line text field is
#   no place for an article, so the form's "Open the editor" button opens this page with
#   the wallet session's id (?s=...). The text saved there is attached to that session;
#   the author goes back to the wallet and continues.
#     action=config | save
#
# Public, no login, no database. The server never signs anything. What it keeps: a
# short-lived note per draft and per editor session (CACHE_DIR/tx/). A draft is text
# its author is about to make public.

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/..";
use CGI ();
use JSON::PP ();
use Math::BigInt;
use File::Spec;
use Fcntl ();
use Encode ();
use Digest::SHA qw(sha256_hex hmac_sha256_hex);
use AppConfig qw(cfg base_url chain);
use MosaikKit;

use constant APP_VERSION => 1;
use constant ERG         => '0' x 64;
use constant MAX_CHARS   => 100000;    # text of one post; the chain limit (40,000 bytes after compression) is checked by the helper

my @LANGS = (en => 'English', de => 'Deutsch', es => "Espa\x{f1}ol", hu => 'Magyar', id => 'Bahasa Indonesia', it => 'Italiano',
             pl => 'Polski', pt => "Portugu\x{ea}s", ru => "\x{420}\x{443}\x{441}\x{441}\x{43a}\x{438}\x{439}", sk => "Sloven\x{10d}ina",
             tr => "T\x{fc}rk\x{e7}e", zh => "\x{4e2d}\x{6587}");
my %LANG = @LANGS;
# the kinds of post, in the order of the Type list (a profile has its own form)
my @KINDS = qw(article news blog announcement);
my %KIND_NAME = (article => 'Article', news => 'News', blog => 'Blog post', announcement => 'Announcement');

$CGI::POST_MAX        = 600 * 1024;    # a form post carries the whole text
$CGI::DISABLE_UPLOADS = 1;

my $cgi = CGI->new;
print $cgi->header(-type => 'application/json', -charset => 'utf-8', -cache_control => 'no-store');

my $BASE = base_url('sigmacontribute');
my $API  = "$BASE/api.pl";
my $SITE = cfg('CONTRIBUTE_SITE_URL', 'https://ergoplatform.org');
$SITE =~ s{/+$}{};

my $action = $cgi->url_param('action');
$action = $cgi->param('action') unless defined $action && $action ne '';
$action = '' unless defined $action;
my $KIND = $cgi->url_param('k');
$KIND = 'post' unless defined $KIND && $KIND eq 'profile';
my $EDIT = $cgi->url_param('e');
$EDIT = '' unless defined $EDIT && $EDIT =~ /^[0-9a-f]{64}\z/ && $KIND eq 'post';

# The wallet session's id for the editor page. It is carried in the action URLs;
# a fresh one is issued whenever the wallet arrives without a valid one.
my $SESSION = $cgi->url_param('s');
$SESSION = new_session() unless session_ok($SESSION);

my %mosaik  = ('' => \&act_app, home => \&act_home, form => \&act_form, text => \&act_text, preview => \&act_preview,
               status => \&act_status);
my %plain   = (notify => \&act_notify);
my %browser = (config => \&web_config, save => \&web_save);

if ($cgi->cgi_error) {
    die_json($cgi->cgi_error =~ /413/ ? 'That is too much text for one post.' : 'Bad request');
}
elsif ($action eq 'ergopay') {
    eval { act_ergopay(); 1 } or do { warn "sigmacontribute: ergopay failed: $@"; ergopay_error('Something went wrong. Please try again.') };
}
elsif (exists $mosaik{$action}) {
    eval { $mosaik{$action}->(); 1 } or do { warn "sigmacontribute: '$action' failed: $@"; mosaik_dialog('Something went wrong. Please try again.') };
}
elsif (exists $plain{$action}) {
    eval { $plain{$action}->(); 1 } or do { warn "sigmacontribute: '$action' failed: $@"; notify_json(undef, 0, 240) };
}
elsif (exists $browser{$action}) {
    eval { $browser{$action}->(); 1 } or do { warn "sigmacontribute: '$action' failed: $@"; die_json('Something went wrong') };
}
else {
    die_json('Unknown action');
}
exit;

# ================================================================ sessions ==
# A session id is issued only by the wallet screens and is signed with a secret
# that never leaves this server, so the editor page cannot be used from anywhere
# else. Format: 16 hex time + 16 hex random + 32 hex signature. Valid for 6 hours
# (writing takes a while).

sub server_secret {
    my $cd = cache_dir() or return undef;
    my $file = File::Spec->catfile($cd, 'contribute-secret');
    if (!-s $file) {
        my $new = (new_nonce() // '') . (new_nonce() // '');
        return undef unless length($new) == 64;
        my $old = umask 0077;
        if (sysopen(my $fh, $file, Fcntl::O_WRONLY | Fcntl::O_CREAT | Fcntl::O_EXCL)) { print {$fh} $new; close $fh }
        umask $old;
    }
    open(my $fh, '<', $file) or return undef;
    my $secret = <$fh>;
    close $fh;
    return (defined $secret && $secret =~ /^([0-9a-f]{64})/) ? $1 : undef;
}

sub new_session {
    my $secret = server_secret() or return '';
    my $rand = new_nonce() or return '';
    my $body = sprintf('%016x', time) . substr($rand, 0, 16);
    return $body . substr(hmac_sha256_hex($body, $secret), 0, 32);
}

sub session_ok {
    my ($s) = @_;
    return 0 unless defined $s && $s =~ /^([0-9a-f]{32})([0-9a-f]{32})\z/;
    my ($body, $sig) = ($1, $2);
    my $secret = server_secret() or return 0;
    return 0 unless substr(hmac_sha256_hex($body, $secret), 0, 32) eq $sig;
    my $age = time - hex(substr($body, 0, 16));
    return ($age >= 0 && $age < 6 * 3600) ? 1 : 0;
}

sub session_key { return substr(sha256_hex("text|$_[0]"), 0, 32) }    # where a session's text is stored

sub session_text {
    my $note = load_record(session_key($SESSION));
    return ($note && ($note->{app} // '') eq 'contribute-text' && defined $note->{text}) ? $note->{text} : '';
}

sub save_session_text {
    my ($session, $text) = @_;
    save_record(session_key($session), { app => 'contribute-text', text => $text, t => time });
    my $back = load_record(session_key($session));
    return ($back && defined $back->{text} && $back->{text} eq $text) ? 1 : 0;
}

# =============================================================== validation ==

sub posted_values {
    my $raw = $cgi->param('POSTDATA');
    return {} unless defined $raw && length $raw;
    my $v = eval { JSON::PP->new->utf8->decode($raw) };
    return ref $v eq 'HASH' ? $v : {};
}

sub trim { my ($s) = @_; return '' unless defined $s && !ref $s; $s =~ s/^\s+|\s+\z//g; return $s }

sub good_address { my ($a) = @_; return (defined $a && !ref $a && $a =~ /^[1-9A-HJ-NP-Za-km-z]{40,60}\z/) ? $a : undef }

sub is_true { my ($v) = @_; return (defined $v && (JSON::PP::is_bool($v) ? ($v ? 1 : 0) : ("$v" =~ /^(1|true)\z/ ? 1 : 0))) ? 1 : 0 }

# What the form holds -> the fields of a post, as the helper wants them. The text typed
# in the wallet wins; when that field is empty, the text saved on the editor page is used.
sub draft_from {
    my ($v) = @_;
    my %d = (kind => 'article', map({ $_ => trim($v->{$_}) } qw(title summary image)));
    $d{lang} = (defined $v->{lang} && !ref $v->{lang} && $LANG{ $v->{lang} }) ? $v->{lang} : 'en';
    if ($KIND eq 'profile') {
        $d{kind} = 'profile';
        $d{body} = '';
        for my $k (qw(xh tg)) { $d{$k} = trim($v->{$k}); $d{$k} =~ s/^\@//; }
    }
    else {
        $d{kind}     = $v->{type} if (defined $v->{type} && !ref $v->{type} && $KIND_NAME{$v->{type}});
        $d{body}     = trim($v->{body});
        $d{body}     = session_text() unless length $d{body};
        $d{for_x}    = is_true($v->{forx}) ? JSON::PP::true : JSON::PP::false;
        $d{replaces} = $EDIT if $EDIT;
    }
    return \%d;
}

sub describe {    # the post "Title" / your profile
    my ($d) = @_;
    return ($d->{kind} // '') eq 'profile' ? 'your profile' : "the post \x{201C}" . ($d->{title} // '') . "\x{201D}";
}

sub ergopay_host { my $h = $BASE; $h =~ s{^https?://}{}; return $h }

sub new_draft {    # store what is to be published under a random id; the wallet later asks for it by that id
    my ($d) = @_;
    my $nonce = new_nonce();
    return undef unless defined $nonce && record_file($nonce);
    save_record($nonce, { %$d, app => 'contribute', t => time });
    return load_record($nonce) ? $nonce : undef;
}

# ============================================================ Mosaik views ==

sub text_field {
    my ($id, $label, $value, $max, %o) = @_;
    return child(O(type => 'TextInputField', id => $id, value => (defined $value && length $value ? $value : undef),
                   placeholder => $label, onValueChanged => 'clearResult',
                   minValue => N($o{min} // 0), maxValue => N($max)), align => 'JUSTIFY');
}

sub hint { return child(label($_[0], 'BODY2', color => 'SECONDARY'), align => 'START') }
sub head { return child(label($_[0], 'BODY1BOLD'), align => 'START') }

sub result_placeholder {
    return O(type => 'Box', id => 'result', children => [ button('Preview', 'preview') ]);
}

sub address_card {
    my ($addr, $on_change, $note) = @_;
    return child(card(column([
        head('Your wallet address'),
        O(type => 'ErgoAddressChooseButton', id => 'address', value => $addr, onValueChanged => $on_change,
          style => $addr ? 'BUTTON_SECONDARY' : undef),
        hint($note),
    ], padding => 'DEFAULT', spacing => 'HALF_DEFAULT')), align => 'JUSTIFY');
}

# The start screen asks for the address first. Once it is known, the screen says what that
# address may do on the site and lists its posts. -> (view, extra actions)
sub home_view {
    my $addr = good_address(posted_values()->{address});
    my @kids = (
        label('SigmaContribute', 'HEADLINE1', color => 'PRIMARY'),
        label('Publish on ergoplatform.org from your wallet', 'BODY2', color => 'SECONDARY', talign => 'CENTER'),
        address_card($addr, 'home', 'Choose the address that holds your contributor token. Your posts are stored in this wallet.'),
    );
    my @extra;
    if ($addr) {
        my $info = chain('postinfo', { address => $addr });
        if (!$info->{ok}) {
            push @kids, child(card(column([
                child(label($info->{error} || 'The Ergo network could not be reached. Please try again.', 'BODY1'), align => 'START'),
                button('Try again', 'home', style => 'SECONDARY'),
            ], padding => 'DEFAULT', spacing => 'HALF_DEFAULT')), align => 'JUSTIFY');
        }
        elsif (!$info->{pass}) {
            push @extra, O(type => 'BrowserAction', url => "$SITE/en/contributors/", id => 'howTo');
            push @kids, child(card(column([
                head('No contributor token on this address'),
                child(label('Only wallets that hold a contributor token can publish on ergoplatform.org. '
                            . 'Ask for one in the Ergo dev or main chat. Once it is in your wallet, you publish without asking anyone.',
                            'BODY1'), align => 'START'),
                button('How it works', 'howTo', style => 'TEXT'),
            ], padding => 'DEFAULT', spacing => 'HALF_DEFAULT')), align => 'JUSTIFY');
        }
        else {
            my $name = $info->{pass}{name};
            push @kids, child(card(column([
                child(label("\x{2713} Contributor" . (defined $name && length $name ? ": $name" : ''), 'BODY1BOLD', color => 'PRIMARY'), align => 'START'),
                child(label('Write news, a blog post, an article or an announcement. It is saved in a token in your own wallet, and the website reads it from the blockchain.',
                            'BODY1'), align => 'START'),
                button('Write a post', 'goPost'),
                button($info->{profile} ? 'Change my profile' : 'Set up my profile', 'goProfile', style => 'SECONDARY'),
            ], padding => 'DEFAULT', spacing => 'HALF_DEFAULT')), align => 'JUSTIFY');

            my @posts = ref $info->{posts} eq 'ARRAY' ? @{ $info->{posts} } : ();
            if (@posts) {
                my @rows = (child(label('Your posts', 'HEADLINE2'), align => 'START'));
                my $i = 0;
                for my $p (@posts) {
                    next unless ref $p eq 'HASH' && ($p->{id} // '') =~ /^[0-9a-f]{64}\z/;
                    my $id = 'edit' . $i++;
                    push @extra, O(type => 'BackendRequestAction', url => "$API?action=form&k=post&s=$SESSION&e=$p->{id}", id => $id, postValues => 'VALID'),
                                 O(type => 'BrowserAction', url => "$SITE/en/articles/read/?id=$p->{id}", id => "view$id");
                    push @rows,
                        O(type => 'HorizontalRule', vPadding => 'HALF_DEFAULT'),
                        child(label($p->{title}, 'BODY1BOLD', lines => 2), align => 'START'),
                        hint(day_of($p->{time}) . " \x{b7} " . ($KIND_NAME{$p->{kind}} || 'Article') . ($p->{edited} ? " \x{b7} edited" : '')),
                        child(row([ button('Edit', $id, style => 'SECONDARY'), button('View', "view$id", style => 'TEXT') ], spacing => 'DEFAULT'), align => 'START');
                }
                push @kids, child(card(column(\@rows, padding => 'DEFAULT', spacing => 'HALF_DEFAULT')), align => 'JUSTIFY');
            }
        }
    }
    push @kids, label('Publishing costs the Ergo network fee, and a few thousandths of an ERG stay in your wallet with each post. '
                      . 'Your wallet signs; SigmaContribute never holds your funds.', 'BODY2', color => 'SECONDARY', talign => 'CENTER');
    return (column(\@kids, id => 'main', padding => 'DEFAULT', spacing => 'DEFAULT'), @extra);
}

sub day_of {
    my ($ms) = @_;
    return '' unless defined $ms && "$ms" =~ /^\d{10,16}\z/;
    my @t = gmtime(int($ms / 1000));
    return sprintf('%d %s %d', $t[3], (qw(Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec))[ $t[4] ], $t[5] + 1900);
}

# The text part of the post form is an element of its own ('editor'). Nothing tells the wallet
# that the browser page saved, so the author says so with "I saved the text", which replaces
# just this part: what was typed, and the place on the screen, stay as they are.
sub editor_view {
    my $n = length(session_text());
    my @rows = $n
        ? (child(label("\x{2713} Text from the editor: " . fmt_amount($n, 0) . ' characters', 'BODY1', color => 'PRIMARY'), align => 'START'),
           button('Open the editor to change it', 'openWeb', style => 'SECONDARY'),
           button('I saved the text', 'textSaved', style => 'TEXT'))
        : (button('Open the editor', 'openWeb', style => 'SECONDARY'),
           hint('The editor opens in your browser and has room for paragraphs, headings and links. '
                . 'Save there, come back here and tap "I saved the text".'),
           button('I saved the text', 'textSaved', style => 'TEXT'));
    return column(\@rows, id => 'editor', spacing => 'HALF_DEFAULT');
}

sub form_view {
    my ($v, $result, $editing) = @_;
    my $addr = good_address($v->{address});
    my $profile = $KIND eq 'profile';
    my @kids = (
        label('SigmaContribute', 'HEADLINE1', color => 'PRIMARY'),
        child(row([ child(label($profile ? 'Your profile' : ($EDIT ? 'Edit a post' : 'Write a post'), 'HEADLINE2'), weight => N(1)),
                    button('Back', 'home', style => 'TEXT') ]), align => 'JUSTIFY'),
        address_card($addr, 'clearResult', 'The post is published from this address and stored in this wallet.'),
    );
    push @kids, notice("Editing \x{201C}$editing\x{201D}. Publishing creates a new version that replaces it on the site. "
                       . 'It keeps its place in the list and is marked as edited.')
        if $EDIT && defined $editing;

    my @form;
    if ($profile) {
        @form = (
            head('Display name'), text_field('title', 'Your name on the site', trim($v->{title}), 100, min => 1),
            head('Short bio'), text_field('summary', 'A sentence or two about you', trim($v->{summary}), 280),
            head('Picture link (optional)'), text_field('image', 'https://', trim($v->{image}), 300),
            head('X handle (optional)'), text_field('xh', 'without @', trim($v->{xh}), 33),
            head('Telegram handle (optional)'), text_field('tg', 'without @', trim($v->{tg}), 33),
            hint('Your profile shows on the Contributors page and under your posts. Your newest profile replaces older ones.'),
        );
    }
    else {
        my $type = (defined $v->{type} && !ref $v->{type} && $KIND_NAME{$v->{type}}) ? $v->{type} : 'article';
        my $lang = (defined $v->{lang} && !ref $v->{lang} && $LANG{ $v->{lang} }) ? $v->{lang} : 'en';
        @form = (
            head('Type'),
            child(dd3(O(type => 'DropDownList', id => 'type', value => $type, onValueChanged => 'clearResult',
                        entries => O(map { $_ => $KIND_NAME{$_} } @KINDS))), align => 'JUSTIFY'),
            head('Title'), text_field('title', 'Title of the post', trim($v->{title}), 100, min => 1),
            head('Summary'), text_field('summary', 'One or two sentences', trim($v->{summary}), 280),
            hint('Shown on the list of posts, in wallets and in link previews.'),
            head('Language of the post'),
            child(O(type => 'DropDownList', id => 'lang', value => $lang, onValueChanged => 'clearResult', entries => O(@LANGS)), align => 'JUSTIFY'),
            head('Cover image link (optional)'), text_field('image', 'https://', trim($v->{image}), 300),
            head('Text'),
            child(editor_view(), align => 'JUSTIFY'),
            text_field('body', 'Or type a short text here', trim($v->{body}), 20000),
            hint('Markdown works: # heading, **bold**, [link](https://...). If you type here, this is used in place of the editor\'s text.'),
            child(O(type => 'CheckboxLabel', id => 'forx', text => 'Suggest this post for the Ergo X account', style => 'BODY1BOLD',
                    value => (is_true($v->{forx}) ? TRUE : FALSE), onValueChanged => 'clearResult'), align => 'START'),
            hint('Your summary becomes the tweet, followed by a link to the post, so write the summary like a tweet. Nothing is posted automatically.'),
        );
    }
    push @kids, child(card(column(\@form, padding => 'DEFAULT', spacing => 'HALF_DEFAULT')), align => 'JUSTIFY');
    push @kids, child($result || result_placeholder(), align => 'JUSTIFY');
    return column(\@kids, id => 'main', padding => 'DEFAULT', spacing => 'DEFAULT');
}

sub base_actions {
    my $e = $EDIT ? "&e=$EDIT" : '';
    return (
        # VALID, not NONE: the chosen address travels between the start screen and the forms.
        O(type => 'BackendRequestAction', url => "$API?action=form&k=post&s=$SESSION",    id => 'goPost',    postValues => 'VALID'),
        O(type => 'BackendRequestAction', url => "$API?action=form&k=profile&s=$SESSION", id => 'goProfile', postValues => 'VALID'),
        O(type => 'BackendRequestAction', url => "$API?action=home&s=$SESSION",           id => 'home',      postValues => 'VALID'),
        O(type => 'BackendRequestAction', url => "$API?action=preview&k=$KIND&s=$SESSION$e", id => 'preview', postValues => 'VALID'),
        O(type => 'BrowserAction', url => "$BASE/?s=$SESSION", id => 'openWeb'),
        O(type => 'BackendRequestAction', url => "$API?action=text&k=post&s=$SESSION$e", id => 'textSaved', postValues => 'NONE'),
        O(type => 'ChangeSiteAction', id => 'clearResult', newContent => O(view => result_placeholder())),
    );
}

sub mosaik_action { out_json(O(appVersion => N(APP_VERSION), action => $_[0])) }
sub mosaik_dialog { mosaik_action(O(type => 'DialogAction', id => 'msg', message => $_[0], positiveButtonText => 'OK')) }
sub mosaik_replace {
    my ($view, @extra) = @_;
    mosaik_action(O(type => 'ChangeSiteAction', id => 'show', newContent => O(actions => [ base_actions(), @extra ], view => $view)));
}

sub result_box {
    my ($rows) = @_;
    return O(type => 'Box', id => 'result',
             children => [ child(card(column($rows, padding => 'DEFAULT', spacing => 'HALF_DEFAULT')), hAlign => 'JUSTIFY') ]);
}

# ================================================================== Mosaik ==

sub act_app {
    my ($view, @extra) = home_view();
    out_json(O(
        manifest => O(
            appName => 'SigmaContribute', appDescription => 'Write, publish and edit posts on ergoplatform.org.',
            iconUrl => "$BASE/icon.png", appVersion => N(APP_VERSION), targetMosaikVersion => N(v3(3, 2)),
            targetCanvasDimension => 'COMPACT_WIDTH', cacheLifetime => N(0),
            notificationCheckUrl => "$API?action=notify",
        ),
        actions => [ base_actions(), @extra ],
        view    => $view,
    ));
}

sub act_home { mosaik_replace(home_view()) }

sub act_form {
    my $v = posted_values();
    my $addr = good_address($v->{address});
    my %fill = (address => $addr);
    my $editing;
    if ($EDIT) {
        # the old version fills the form; its text goes to the editor session
        my $p = chain('posttext', { id => $EDIT });
        return mosaik_dialog($p->{error} || 'That post could not be loaded. Please try again.') unless $p->{ok};
        return mosaik_dialog('A profile is changed with "Change my profile".') if ($p->{kind} // '') eq 'profile';
        return mosaik_dialog('The editor is unavailable right now. Please try again later.')
            unless save_session_text($SESSION, defined $p->{body} ? $p->{body} : '');
        @fill{qw(title summary image lang)} = @$p{qw(title summary image lang)};
        $fill{type} = $p->{kind};
        $fill{forx} = $p->{for_x} ? 1 : 0;
        $editing = $p->{title};
    }
    elsif ($KIND eq 'profile') {
        my $info = $addr ? chain('postinfo', { address => $addr }) : {};
        my $p = ref $info->{profile} eq 'HASH' ? $info->{profile} : {};
        @fill{qw(title summary image xh tg)} = @$p{qw(title summary image xh tg)};
        $fill{title} = $info->{pass}{name} if !length(trim($fill{title})) && ref $info->{pass} eq 'HASH';
    }
    else {
        save_session_text($SESSION, '') if length session_text();    # a new post starts with an empty editor
    }
    mosaik_replace(form_view(\%fill, undef, $editing));
}

sub act_text {    # "I saved the text"
    return mosaik_dialog('No text has arrived yet. Tap "Open the editor", write, tap Save there, then come back.')
        unless length session_text();
    mosaik_replace(editor_view());
}

sub act_preview {
    my $v = posted_values();
    my $addr = good_address($v->{address}) or return mosaik_dialog('Choose your wallet address first.');
    my $d = draft_from($v);
    return mosaik_dialog($KIND eq 'profile' ? 'Enter your display name.' : 'Enter a title.') unless length $d->{title};
    return mosaik_dialog('Write the text first: tap "Open the editor", or type a short text in the field.')
        if $KIND ne 'profile' && !length $d->{body};
    return mosaik_dialog('The text is too long for one post.') if length($d->{body}) > MAX_CHARS;

    my $pack = chain('postpack', $d);
    return mosaik_dialog($pack->{error} || 'The post could not be checked. Please try again.') unless $pack->{ok};
    my $nonce = new_draft($d);
    return mosaik_dialog('Publishing is unavailable right now. Please try again later.') unless $nonce;
    watch_add('contribute', $nonce);    # so the wallet's notification check can report the outcome

    my $fee    = $pack->{miner_fee};
    my $locked = Math::BigInt->new($pack->{locked})->badd(1000000);    # the text boxes, and the box that carries the contributor token
    my @rows;
    if ($KIND eq 'profile') {
        push @rows, kv_row('Profile', $d->{title});
        push @rows, kv_row('X', "\@$d->{xh}") if length $d->{xh};
        push @rows, kv_row('Telegram', "\@$d->{tg}") if length $d->{tg};
    }
    else {
        push @rows, kv_row($KIND_NAME{$d->{kind}} || 'Article', $d->{title}),
                    kv_row('Language', $LANG{ $d->{lang} }),
                    kv_row('Text', fmt_amount(length $d->{body}, 0) . ' characters'),
                    kv_row('Stored as', fmt_amount($pack->{packed_bytes}, 0) . ' bytes in ' . $pack->{boxes} . ($pack->{boxes} == 1 ? ' box' : ' boxes'));
        push @rows, child(label('This is a new version of a post you published. The old version leaves the lists.', 'BODY2', color => 'SECONDARY'), align => 'START')
            if $EDIT;
        if ($d->{for_x}) {
            my $room = 280 - 25 - length $d->{summary};    # the tweet is the summary, a line break and a link (23 characters)
            push @rows, !length $d->{summary} ? notice('Suggested for X, but there is no summary. The summary is the tweet: add one.', style => 'BODY2BOLD')
                      : $room < 0             ? notice('Suggested for X, but the summary is ' . (-$room) . ' characters too long for a tweet.', style => 'BODY2BOLD')
                      :                         child(label("Suggested for X. Your summary is the tweet ($room characters left).", 'BODY2', color => 'SECONDARY'), align => 'START');
        }
    }
    push @rows,
        kv_row('Network fee', fmt_amount($fee, 9) . ' ERG'),
        kv_row('Stays in your wallet', fmt_amount($locked->bstr, 9) . ' ERG'),
        child(label('Your contributor token is spent and returned to you in the same transaction. That is the proof you wrote it.', 'BODY2', color => 'SECONDARY'), align => 'START'),
        child(label('Text on a blockchain is public and stays in its history for good. Do not publish anything private.', 'BODY2BOLD'), align => 'START');

    # Enough ERG for the fee, the new boxes and the change box? An estimate (the builder decides
    # for real); if the balance cannot be read the button is shown.
    my $need = $locked->copy->badd($fee)->badd(1000000);
    my $bal  = chain('balance', { address => $addr, token => ERG });
    if ($bal->{ok} && ($bal->{balance} // '') =~ /^\d+\z/ && Math::BigInt->new($bal->{balance})->bcmp($need) < 0) {
        push @rows, label('Not enough ERG: this address holds ' . fmt_amount($bal->{balance}, 9) . ' ERG, and publishing needs about '
                          . fmt_amount($need->bstr, 9) . ' ERG.', 'BODY1', talign => 'CENTER'),
                    button('Check again', 'preview', style => 'SECONDARY');
    }
    else { push @rows, button($KIND eq 'profile' ? 'Publish profile' : ($EDIT ? 'Publish new version' : 'Publish'), 'pay') }
    my $e = $EDIT ? "&e=$EDIT" : '';
    mosaik_replace(result_box(\@rows),
        O(type => 'BackendRequestAction', url => "$API?action=status&k=$KIND&s=$SESSION$e&n=$nonce", id => 'status', postValues => 'NONE'),
        O(type => 'ErgoPayAction', id => 'pay', onFinished => 'status',
          url => 'ergopay://' . ergopay_host() . "/api.pl?action=ergopay&n=$nonce&addr=$addr"));
}

sub post_status {    # -> (state, record) ; states: none | waiting | pending | confirmed | failed | unknown | lost
    my ($nonce) = @_;
    my $rec = load_record($nonce) or return ('none');
    return ('none') unless ($rec->{app} // '') eq 'contribute';
    return ('waiting', $rec) unless $rec->{tx_id};
    my $r = chain('status', { tx_id => $rec->{tx_id}, watch_box => $rec->{watch_box}, mode => 'mint', address => $rec->{address} });
    return ('unknown', $rec) unless $r->{ok};
    my $state = $r->{state} // 'unknown';
    $state = 'lost' if $state eq 'unknown' && time - ($rec->{t_built} || time) > 180;
    return ($state, $rec);
}

sub act_status {
    my $nonce = $cgi->url_param('n');
    return mosaik_dialog('Unknown post.') unless defined $nonce && $nonce =~ /^[0-9a-f]{32}\z/;
    my ($state, $rec) = post_status($nonce);
    my $e     = $EDIT ? "&e=$EDIT" : '';
    my $self  = O(type => 'BackendRequestAction', url => "$API?action=status&k=$KIND&s=$SESSION$e&n=$nonce", id => 'status', postValues => 'NONE');
    my $again = button('Refresh status', 'status', style => 'SECONDARY');
    my $back  = button('Back to the form', 'clearResult', style => 'TEXT');
    my $row   = sub { child(label($_[0], $_[1] || 'BODY1'), align => 'START') };
    my (@rows, @extra);

    if ($state eq 'none' || $state eq 'waiting') {
        @rows = ($row->('Waiting for your wallet', 'BODY1BOLD'),
                 $row->('Your wallet has not picked up this post yet. If you cancelled signing, nothing happened.'), $again, $back);
    }
    elsif ($state eq 'confirmed') {
        my $profile = ($rec->{kind} // '') eq 'profile';
        push @extra, O(type => 'BrowserAction', id => 'viewPost',
                       url => $profile ? "$SITE/en/contributors/" : "$SITE/en/articles/read/?id=$rec->{token_id}");
        @rows = (status_title('Published', 'done'),
                 $row->(ucfirst(describe($rec)) . ' is on the Ergo blockchain. The website shows it within about ten minutes.'),
                 button($profile ? 'Open the Contributors page' : 'View your post', 'viewPost', style => 'SECONDARY'),
                 button('Back to the start', 'home', style => 'TEXT'));
    }
    elsif ($state eq 'pending') {
        @rows = (status_title('Submitted', 'wait'), $row->('Waiting for the next block (about two minutes).'), $again);
    }
    elsif ($state eq 'failed') {
        @rows = (status_title('It did not go through', 'fail'),
                 $row->('The funds it needed were spent by another transaction first. Nothing was lost. Preview again.'),
                 button('Preview again', 'preview'), $back);
    }
    elsif ($state eq 'lost') {
        @rows = ($row->('Not found on the network', 'BODY1BOLD'),
                 $row->("Your transaction never appeared. If you cancelled signing, nothing happened. Otherwise check your wallet's history before trying again."),
                 $again, $back);
    }
    else {
        @rows = ($row->('Waiting for the network', 'BODY1BOLD'),
                 $row->('Your transaction has not shown up yet. This can take a moment after signing.'), $again, $back);
    }
    mosaik_replace(result_box(\@rows), $self, @extra);
}

sub act_notify {
    notify_json(notifications('contribute', sub {
        my ($it) = @_;
        my ($state, $rec) = post_status($it->{n});
        $rec ||= $it;
        return (1, 'Published: ' . describe($rec) . ' is on ergoplatform.org.')            if $state eq 'confirmed';
        return (1, 'Publishing ' . describe($rec) . ' did not go through. Nothing was lost.') if $state eq 'failed';
        return (1) if $state =~ /^(none|lost)\z/;
        return (0);
    }));
}

# ================================================================= ErgoPay ==

sub ergopay_error { out_json(O(message => $_[0], messageSeverity => 'ERROR')) }

sub act_ergopay {
    my $nonce = $cgi->param('n');
    my $addr  = $cgi->param('addr');
    return ergopay_error('Invalid request.')
        unless defined $nonce && $nonce =~ /^[0-9a-f]{32}\z/ && defined $addr && $addr =~ /^[1-9A-HJ-NP-Za-km-z]{40,60}\z/;
    my $d = load_record($nonce) or return ergopay_error('This draft has expired. Start again in SigmaContribute.');
    return ergopay_error('This request is not valid. Start again in SigmaContribute.') unless ($d->{app} // '') eq 'contribute';
    return ergopay_error('This post was already submitted. Start a new one in SigmaContribute.')
        if $d->{tx_id} && (post_status($nonce))[0] =~ /^(pending|confirmed)\z/;

    my $r = chain('postbuild', { map({ $_ => $d->{$_} } qw(kind title summary lang image body for_x replaces xh tg)), address => $addr });
    return ergopay_error($r->{error} || 'The post could not be prepared. Please try again.') unless $r->{ok};
    save_record($nonce, { %$d, tx_id => $r->{tx_id}, token_id => $r->{token_id}, watch_box => $r->{watch_box},
                          address => $r->{address}, t_built => time });
    warn "sigmacontribute: built $d->{kind} tx $r->{tx_id}\n";    # audit trail, public data only
    out_json(O(
        reducedTx       => $r->{reduced_tx},
        address         => $r->{address},
        message         => 'SigmaContribute: publish ' . describe($d) . ' on ergoplatform.org. Network fee '
                           . fmt_amount($r->{miner_fee}, 9) . ' ERG. The text becomes public and stays in the blockchain\'s history.',
        messageSeverity => 'INFORMATION',
    ));
}

# ============================================================ browser page ==

sub web_session {    # the session id the page was opened with (FormData field s), if it is a valid one
    my $s = $cgi->param('s');
    return session_ok($s) ? $s : undef;
}

sub web_config {
    my $s = web_session() or return success_json(editor => N(0), max_chars => N(MAX_CHARS));
    my $note = load_record(session_key($s));
    my $text = ($note && ($note->{app} // '') eq 'contribute-text' && defined $note->{text}) ? $note->{text} : '';
    success_json(editor => N(cache_dir() ? 1 : 0), max_chars => N(MAX_CHARS), text => $text);
}

sub web_save {
    my $session = web_session()
        or return die_json('This page has expired. Go back to SigmaContribute in your Ergo wallet and tap "Open the editor" again.');
    my $raw = $cgi->param('text');
    return die_json('No text received.') unless defined $raw;
    my $text = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
    return die_json('The text could not be read.') unless defined $text;
    $text =~ s/\r\n?/\n/g;
    $text =~ s/[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]//g;
    return die_json('The text is too long for one post (limit ' . fmt_amount(MAX_CHARS, 0) . ' characters).') if length($text) > MAX_CHARS;
    return die_json('The text could not be saved. Please try again.') unless save_session_text($session, $text);
    success_json(chars => N(length $text));
}
