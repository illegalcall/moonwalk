"""Fast (<2 ms) context-aware phonetic & fuzzy STT transcript correction with zero external dependencies.

Corrects real speech-recognition misses against the user's live desktop context (frontmost app, window title,
open tabs, installed apps, AX labels, memory notes) while aggressively protecting normal English sentences
from false positives.
"""
from __future__ import annotations

import functools
import re

# Separators commonly used inside browser tab titles and macOS window titles.
_TITLE_SEP_RE = re.compile(r"\s+(?:—|–|-|\||·|•)\s+|:\s+")
_BADGE_RE = re.compile(r"^(?:\(\d+\+?\)|\[\d+\+?\]|[•●*]\s*)\s*")
_URL_HOST_RE = re.compile(r"(?:https?://)?(?:www\.)?([a-z0-9-]+)\.(?:com|org|net|io|dev|ai|app|co|so|gg|me)\b", re.I)
_TOKEN_RE = re.compile(r"[A-Za-z0-9]+(?:[-'][A-Za-z0-9]+)*|[^A-Za-z0-9]+")
_WORD_RE = re.compile(r"^[A-Za-z][A-Za-z0-9'-]*$")
_SECRET_RE = re.compile(
    r"\b(?:sk|pk|rk)[-_][\w-]{12,}|\bgh[opusr]_\w{16,}|\bxox[abprs]-[\w-]{10,}|\bAKIA[0-9A-Z]{16}\b|"
    r"-----BEGIN|\b(?:\d[ -]?){13,19}\b|\b(?:password|passcode|passwd|secret|api key|token)\b",
    re.I,
)

# Pure function words that should never participate in 2-word exact concatenation joins (e.g. "in box" != "Inbox").
_FUNCTION_WORDS = frozenset(
    "a an and are as at be by can do for from go has have he her his i if in is it its me my no not of on or "
    "our out so that the their them then there these they this to up us was we were what when where which who "
    "will with you your".split()
)

# Generic app/UI nouns not useful as standalone vocab extracts from multi-word names or AX labels.
_GENERIC_UI = frozenset(
    "about account add all app application apps apply audio back browser button cancel changes check clear "
    "client close comment comments compose confirm continue copy create cut dashboard default delete desktop "
    "details dialog doc docs document documents done down download downloads draft drafts edit editor email "
    "empty enter exit file files find folder folders forward full fullscreen general go group help helper "
    "hide history home image images inbox info input insert item items left less list load loading log login "
    "logout main manager media menu message minimize mode more move mute nav navigation new "
    "next no none note notifications ok okay open option options page pages panel paste pause play "
    "player plus preferences prev previous print privacy profile project projects quit redo refresh reload "
    "remove rename reply reset right save search section select send sent server session settings share "
    "sheet show sidebar sign signin signout size skip sort start status stop studio submit tab tabs task "
    "tasks text theme time title toggle toolbar top trash type undo unmute untitled up update upload url "
    "user users value video view volume wait web website window windows workspace yes zoom".split()
)

# High-frequency everyday English words protected from single-word fuzzy rewriting to prevent false positives.
COMMON_WORDS = frozenset(
    (
        "about above account across action actions active actual actually add added adding address admin after "
        "again against agent agents ahead alarm alert align all allow almost alone along already also always "
        "among amount and angle animal another answer answers any anyone anything appear apple apply area "
        "around arrange arrive arrow arrows article aside ask asked asking aspect assign assist attach audio "
        "author auto available average avoid awake aware away back background backup badge balance ball band "
        "bank bar base basic batch battery beach bear beat became because become been before began begin "
        "behind being believe below bench bend beneath beside best better between beyond big bigger biggest "
        "bill billing billion bind bird birth bit black blank block blocks blog blood blue board body bold "
        "book bookmark bookmarks books border both bottom bought bound box boxes branch branches brand break "
        "brief bright bring broad broke broken brother brought brown browse browser brush budget buffer bug "
        "bugs build building built bullet bundle burn burst bus business busy button buttons buy buying "
        "cable cache cafe cake calculate calculated calculating calculation calendar call called calling calm "
        "came camera camp campaign can cancel canceled cannot canvas cap capable capacity capital capture car "
        "card cards care career careful carry case cases cash cast cat catch category cause cell center central "
        "certain chain chair challenge chance change changed changes changing channel chapter character charge "
        "chart chat cheap check checked checking checkout cheese chef chemical chest chief child children chip "
        "choice choose chose chosen church circle city claim class classic clean clear cleared clearly click "
        "clicked clicking client clients climate climb clip clipboard clock clone close closed closer closing "
        "cloth cloud club cluster coach coast coat code codes coffee coin cold collapse collect collection "
        "college color colored colors colour column columns comb combine come comedy comfort coming command "
        "commands comment comments commit common company compare compete complete completed complex component "
        "compose compute computer concept concern conclude condition config confirm conflict connect connected "
        "connection consider consist console constant contact contain container content context continue "
        "contract contrast control controls convert cookie cool copied copy copying core corner correct "
        "cost could count counter country couple course court cover create created creating creation credit "
        "crew crisis criteria critical crop cross crowd crown crucial crude cruise crush crystal cube culture "
        "cup curious current currently cursor curve custom customer cut cycle dad daily damage dance danger "
        "dark darker data database date dates daughter dawn day days dead deal dealer dear death debate debt "
        "decade decent decide decision deck declare decline decorate decrease deep deeper default defeat "
        "defend defense define degree delay delete deleted deliver delivery demand demo dense deny depart "
        "depend deploy deposit depth derive describe desert deserve design designer desire desk desktop "
        "despite destroy detail details detect determine develop device devices dialog diamond diary dict "
        "didnt differ difference different difficult dig digital dimension dinner direct direction directly "
        "director directory dirt dirty disable disabled disagree disappear disaster disc discipline discount "
        "discover discuss disease dish disk dismiss display distance distinct distribute district divide "
        "divided division doctor document documents does doesnt dog doing dollar domain domestic dominate "
        "done dont door double doubt down download downloaded downloads dozen draft drafts drag drain drama "
        "draw drawer drawing drawn dream dress drift drill drink drive driver driving drop dropped drove "
        "drug drum dry duck due dull dump duplicate during dust duty dynamic each eager ear earlier early "
        "earn earth ease easily east easy eat eating echo edge edit edited editing edition editor educate "
        "effect effective effort egg eight either elbow elder elect electric element elements elevate eleven "
        "else email emails embed emerge emotion emphasis empire employ empty enable enabled encode encounter "
        "encourage end ended ending endpoint enemy energy enforce engage engine engineer enhance enjoy enough "
        "ensure enter entered entering entire entity entry envelope environment equal equip era erase error "
        "errors escape especially essay essential establish estate estimate etc even evening event events "
        "eventually ever every everyone everything everywhere evidence evil exact exactly exam examine example "
        "exceed excellent except exchange excite exclude excuse execute exercise exhibit exist existing exit "
        "expand expect expense experience experiment expert explain explicit explore export expose express "
        "extend extension extent external extra extract extreme eye eyes fabric face fact factor factory facts "
        "fade fail failed failing failure faint fair fairly faith fall fallen false familiar family famous "
        "fan fancy far farm fashion fast faster fastest fat fatal father fault favor favorite fear feature "
        "features february fed federal fee feed feedback feel feeling feet fell fellow felt female fence "
        "festival fetch fever few fiber fiction field fifteen fifth fifty fight figure figured figures file "
        "files fill filled film filter final finally finance find finder finding fine finger finish finished "
        "fire firm first fish fit five fix fixed flag flame flash flat flavor flee fleet flesh flex flight "
        "flights flip float flock flood floor flour flow flower fluid flush fly flying focus focused fold "
        "folder folders follow followed following font food fool foot football force forecast foreign forest "
        "forever forget forgot form formal format former formula forth fortune forty forum forward found "
        "foundation founder four fourth fraction fragile frame framework frank free freedom freeze french "
        "frequent fresh friday friend friendly friends fright frog from front frost frozen fruit frustrate "
        "fuel full fully fun function fund fundamental funny fur furnace furnish furniture further fury fuse "
        "future gain galaxy gallery game games gang gap garage garbage garden garlic gas gate gather gauge "
        "gave gaze gear gender gene general generally generate generation generous genius gentle genuine "
        "geography gesture get getting ghost giant gift girl give given giving glad glance glass global globe "
        "glory glove glow glue goal goals goat god goes going gold golden golf gone good goods google goose "
        "gorgeous gossip got govern grab grace grade gradual graduate grain grand grant grape graph grasp "
        "grass grateful grave gravity gray great greater greatest green greet grey grid grief grill grim "
        "grin grind grip grocery groom gross ground group groups grow growing grown growth guard guess guest "
        "guide guilt guitar gulf gun guy habit hack hair half hall halt hammer hand handle hands hang happen "
        "happened happy harbor hard harder hardly hardware harm harmony harvest haste hat hatch hate have "
        "having hawk hazard head header heading headline health healthy heap hear heard hearing heart heat "
        "heaven heavy hedge heel height held helicopter hell hello helmet help helpful helping hence her herb "
        "herd here hero hesitate hey hidden hide high higher highest highlight highly highway hill him himself "
        "hint hip hire his history hit hold holder holding hole holiday hollow holy home homework honest "
        "honey honor hook hope horizon horn horror horse hospital host hot hotel hour hours house household "
        "housing hover how however huge human humble humor hundred hung hunger hungry hunt hurry hurt husband "
        "hut hybrid ice icon icons idea ideal identical identify identity idle ignore ill illegal illness "
        "illustrate image images imagine immediate immediately immense impact implement imply import important "
        "impose impossible impress improve improvement impulse inbox inch incident include included including "
        "income increase indeed independent index indicate individual indoor induce industry infant infect "
        "inflate influence info inform information initial initially initiate inject injure injury ink inline "
        "inner innocent input inputs inquire insect insert inside insight insist inspect inspire install "
        "installed instance instant instead instinct institute instruct instruction instrument insult insure "
        "intact intake integer integrate integrity intellect intend intense intent interact interest interior "
        "internal internet interpret interval interview into introduce invade invalid invent invest investigate "
        "invite involve iron island isolate issue issues italic item items itself jacket jail jam january jar "
        "jaw jazz jeans jelly jerk jet jewel job jobs join joined joint joke journal journey joy judge juice "
        "july jump june jungle junior junk jury just justice justify keen keep keeping kept kernel kettle key "
        "keyboard keys kick kid kids kill kind king kingdom kiss kit kitchen knee kneel knew knife knit knob "
        "knock knot know knowing knowledge known label labor laboratory lace lack ladder lady laid lake lamb "
        "lamp land landscape lane language lap laptop large largely larger laser last late lately later latest "
        "latin latter laugh launch laundry lava law lawn lawyer lay layer lazy lead leader leading leaf league "
        "leak lean leap learn learned learning lease least leather leave leaving lecture left leg legal legend "
        "leisure lemon lend length lens less lesson let letter letters level lever liberal liberty library "
        "license lid lie life lift light lighter lighting like likely limb limit limited line linear lines "
        "link linked links lion lip liquid list listen listening literally literature little live lived living "
        "load loaded loading loan lobby local locate location lock lodge log logic logical login logo logout "
        "lonely long longer look looked looking loop loose lord lose losing loss lost lot loud lounge love "
        "lovely lover low lower lowest loyal luck lucky luggage lumber lump lunch lung luxury lyric machine "
        "mad magazine magic magnet maid mail mailbox main mainly maintain major majority make maker making "
        "male mall mama man manage managed manager manner manual many map maps marble march margin marine mark "
        "marker market married marry mask mass massive master match mate material math matrix matter mature "
        "maximum may maybe mayor meal mean meaning means meant meanwhile measure meat mechanic medal media "
        "medical medicine medium meet meeting meetings melt member memory mental mention menu merchant mercy "
        "mere merely merge merit merry mesh mess message messages metal meter method metric metro middle "
        "midnight might mild mile military milk mill million mind mine mineral minimal minimize minimum minor "
        "minority minus minute minutes miracle mirror misery miss missed missing mission mistake mix mixed "
        "mixture mobile mode model models moderate modern modest modify module moist mold molecule mom moment "
        "monday money monitor monkey monster month monthly months mood moon moral more moreover morning mortal "
        "mostly mother motion motive motor mount mountain mouse mouth move moved movement moving movie much "
        "mud multiple multiply murder muscle museum music musical must mute mutual myself mystery myth nail "
        "naive naked name named names narrow nation national native natural nature naval navigate navigation "
        "navy near nearby nearly neat necessary neck need needed needs negative neglect negotiate neighbor "
        "neither nephew nerve nervous nest net network neutral never nevertheless new newly news newspaper "
        "next nice nickname night nine ninety ninth noble nobody nod noise noisy nominal none nonetheless "
        "nonsense noodle noon nor norm normal normally north northern nose not notable note notebook noted "
        "notes nothing notice notify notion noun novel november now nowhere nuclear number numbers numeric "
        "numerous nurse nut oak obey object objective oblige observe obtain obvious obviously occasion occupy "
        "occur ocean october odd odds off offense offer office officer official often oil okay old older "
        "oldest olive olympic omit once one ongoing onion online only onto open opened opening operate "
        "operation operator opinion opponent opportunity oppose opposite opt optical optimal option options "
        "oral orange orbit order ordinary organ organic organize orient origin original other others otherwise "
        "ought our ours ourselves out outcome outdoor outer outfit outing outlet outline output outside oval "
        "oven over overall overcome overlook overnight oversee owe owl own owned owner ownership oxygen pace "
        "pack package packet pad page pages paid pain painful paint painted painting pair palace pale palm "
        "pan panel panic pants paper parade parallel parcel parent parents park parking part partial "
        "participate particle particular partly partner party pass passage passed passenger passing passion "
        "passive password past paste pat patch path patience patient patrol pattern pause pay paying payment "
        "peace peak peanut pear peasant peculiar pedal peek peel peer pen penalty pencil pending penetrate "
        "penny people pepper per perceive percent percentage perception perfect perform performance perhaps "
        "period permanent permission permit persist person personal personality perspective persuade pet "
        "petition petrol phase phenomenon philosophy phone photo photograph photos phrase physical piano pick "
        "picked picnic picture pie piece pier pig pile pill pillow pilot pin pinch pine pink pint pioneer pipe "
        "pit pitch pity pixel pizza place placed plain plan plane planet plank planned planner planning plant "
        "plastic plate platform play played player playing plaza plead pleasant please pleased pleasure pledge "
        "plenty plot plow plug plum plunge plural plus pocket poem poet poetry point pointed pointer points "
        "poison poke pole police policy polish polite political poll pollute pond pool poor pop popular "
        "populate population porch pork port portable portal portion portrait pose position positive possess "
        "possible possibly post poster pot potato potential pottery pound pour powder power powerful practical "
        "practice praise pray prayer preach precede precious precise predict prefer preference prefix pregnant "
        "prejudice preliminary premier premise premium prepare presence present preserve president press "
        "pressed pressure presume pretend pretty prevail prevent preview previous previously price pricing "
        "pride priest primary prime primitive prince princess principal principle print printed printer prior "
        "priority prison prisoner privacy private privilege prize probable probably probe problem problems "
        "procedure proceed process produce product production profession profile profit program progress "
        "project projects prominent promise promote prompt proof proper properly property proportion proposal "
        "propose prospect protect protein protest proud prove provide provided provider province provision "
        "public publish pull pulled pulse pump punch punish pupil puppy purchase pure purple purpose purse "
        "pursue push pushed put putting puzzle qualify quality quantity quarter queen query quest question "
        "questions queue quick quickly quiet quietly quit quite quote rabbit race racial rack radar radio "
        "radius rage raid rail railroad rain rainbow raise raised rally ram ranch random range rank rapid "
        "rare rarely rash rat rate rather ratio rational raw ray reach reached react reaction read reader "
        "reading ready real reality realize really realm rear reason reasonable rebel rebuild recall receipt "
        "receive recent recently recipe recipient recognize recommend record recover recruit red redo reduce "
        "refer reference refine reflect reform refresh refrigerator refuge refund refuse regard regardless "
        "regime region register regret regular regulate reinforce reject relate related relation relative "
        "relax release relevant reliable relief religion rely remain remark remedy remember remind reminder "
        "remote remove removed rename render renew rent repair repeat replace reply report represent request "
        "require rescue research resemble reserve resident resign resist resolve resort resource respect "
        "respond response responsibility rest restaurant restore restrict result results resume retail retain "
        "retire retreat return reveal revenue reverse review revise revive revolt reward rhythm rib ribbon "
        "rice rich rid ride rider ridge rifle right rigid rim ring riot rip ripe rise risk ritual rival "
        "river road roar roast rob robot robust rock rocket rod role roll roman romance roof room root rope "
        "rose rot rotate rough round route routine row royal rub rubber rubbish rude rug ruin rule ruler "
        "rules rumor run runner running rural rush rust sack sacred sad saddle safe safely safety said sail "
        "saint sake salad salary sale sales salmon salt same sample sand sandwich satellite satisfy saturday "
        "sauce sausage save saved saving saw say saying scale scan scandal scar scarce scare scarf scatter "
        "scene schedule scheme scholar school science scientific scissors scope score scorn scout scrap "
        "scratch scream screen screenshot script scroll scrub sea seal seam search season seat second "
        "secondary secret secretary section sector secure security see seed seek seem seemed seen segment "
        "seize seldom select selected selection self sell seller senate send sender sending senior sense "
        "sensitive sentence separate september sequence series serious seriously servant serve server service "
        "services session sessions set setting settings settle seven seventeen seventy several severe sew "
        "shade shadow shaft shake shall shallow shame shape share shared shark sharp shave she shed sheep "
        "sheer sheet shelf shell shelter shepherd shield shift shine shiny ship shirt shiver shock shoe "
        "shoes shoot shop shopping shore short shorter shortly shot should shoulder shout shove show showed "
        "shower shown shrink shrug shut shuttle shy sibling sick side sidebar siege sigh sight sign signal "
        "signature silence silent silk silly silver similar simple simply sin since sincere sing singer "
        "single sink sir sister sit site sites sitting situation six sixteen sixty size skate skeleton sketch "
        "ski skill skin skip skirt skull sky slab slam slap slash slate slave sleep sleeve slice slide slight "
        "slightly slim slip slope slot slow slowly small smaller smallest smart smash smell smile smoke "
        "smooth snack snake snap snatch sneak sneeze sniff snow soak soap soar soccer social society sock "
        "socket soda sofa soft software soil solar sold soldier sole solid solo solution solve some somebody "
        "somehow someone something sometimes somewhat somewhere son song soon sorry sort soul sound soup "
        "source south southern space spare spark speak speaker special species specific specify specimen "
        "spectacle speech speed spell spend spent sphere spice spider spike spill spin spine spiral spirit "
        "spit spite splash split spoil spoke spoken sponsor spoon sport spot spouse spray spread spring "
        "sprint spy squad square squeeze stable stack stadium staff stage stain stair stake stale stalk "
        "stall stamp stand standard standing star stare start started starting state statement static station "
        "statue status stay steady steak steal steam steel steep steer stem step steps stereo stern stick "
        "sticky stiff still stimulate sting stir stitch stock stomach stone stool stop stopped storage store "
        "storm story stove straight strain strand strange stranger strap strategy straw strawberry stray "
        "streak stream street strength stress stretch strict stride strike string strip stripe strive stroke "
        "strong stronger structure struggle stuck student studio study stuff stumble stump stun stupid style "
        "subject submit subscribe subsequent substance subtle subtract suburb succeed success successful such "
        "suck sudden suddenly suffer sufficient sugar suggest suit suitable suite sulfur sum summary summer "
        "summit sun sunday sunny sunset super superb superior supervise supper supply support suppose supreme "
        "sure surely surface surge surgeon surgery surplus surprise surround survey survive suspect suspend "
        "sustain swallow swamp swan swap swarm sway swear sweat sweater sweep sweet swell swept swift swim "
        "swing switch sword symbol sympathetic sympathy symptom sync system systems tab table tablet tabs "
        "tackle tag tail tailor take taken taking tale talent talk talking tall tame tan tank tap tape target "
        "task tasks taste tax taxi tea teach teacher teaching team tear tease tech technical technique "
        "technology tedious teen teeth telephone telescope television tell telling temper temperature temple "
        "temporary tempt ten tenant tend tendency tender tennis tense tent tenth term terminal terms terrace "
        "terrible territory terror test tested testing text texture than thank thanks that the theater their "
        "them theme themselves then theory therapy there therefore thermal these they thick thief thigh thin "
        "thing things think thinking third thirst thirteen thirty this thorn thorough those though thought "
        "thousand thread threat threaten three threshold threw thrill thrive throat throne through throughout "
        "throw thrown thrust thumb thunder thursday thus tick ticket tide tidy tie tiger tight tile till tilt "
        "timber time timeline timer times timid tin tiny tip tire tired tissue title toast tobacco today toe "
        "together toggle toilet token told tolerate toll tomato tomorrow ton tone tongue tonight too took tool "
        "toolbar tools tooth top topic torch tore torn tornado tortoise toss total totally touch tough tour "
        "tourist tournament toward towards towel tower town toxic toy trace track tract trade tradition "
        "traffic tragedy trail train trainer training trait tram transfer transform transit translate "
        "transparent transport trap trash trauma travel tray tread treasure treat treatment treaty tree trees "
        "tremble tremendous trend trial triangle tribe trick tried trigger trim trip triple triumph trivial "
        "trolley troop trophy tropical trouble trough trouser trout truck true truly trump trunk trust truth "
        "try trying tub tube tuck tuesday tuft tug tulip tumble tumor tuna tune tunnel turkey turn turned "
        "turning turtle tutor twelve twenty twice twin twist two type typed typing typical ugly ultimate "
        "umbrella unable unaware uncle under undergo understand understood undertake undo uneasy uniform "
        "union unique unit unite unity universe university unknown unless unlike unlikely unlimited unload "
        "unlock unnecessary unpack unpleasant until unusual update updated upgrade uphold upon upper upright "
        "upset upstairs upward urban urge urgent usage use used useful user users using usual usually utility "
        "utilize utter vacant vacation vacuum vague valid valley valuable value values valve van vanish vapor "
        "variable variation variety various vary vast vegetable vehicle veil vein velocity velvet vendor "
        "venture venue verb verbal verdict verify version versus vertical very vessel vest veteran via viable "
        "vibrant vice victim victory video view viewer views village villain vine vinegar violate violence "
        "violet violin virtual virtue virus visible vision visit visitor visual vital vivid vocal voice "
        "voices void volcano volley volume voluntary volunteer vote voucher vow vowel voyage wage wagon waist "
        "wait waiting wake walk walking wall wallet wander want wanted war ward warehouse warm warmth warn "
        "warning warrant warrior wash waste watch water waterfall wave wax way ways weak wealth weapon wear "
        "weary weather weave web website wedding wednesday weed week weekend weekly weeks weigh weight weird "
        "welcome weld welfare well went were west western wet whale what whatever wheat wheel when whenever "
        "where whereas wherever whether which while whip whisper whistle white who whoever whole whom whose "
        "why wicked wide widely widen widespread widow width wife wild wildlife will willing win wind window "
        "windows wine wing wink winner winter wipe wire wisdom wise wish wit witch with withdraw within "
        "without witness wizard wolf woman women won wonder wonderful wood wooden wool word words wore work "
        "worked worker working workout workspace world worm worn worry worse worship worst worth worthy would "
        "wound wrap wrath wreck wrist write writer writing written wrong wrote yard yarn yawn year yearly "
        "years yeast yell yellow yes yesterday yet yield yoga you young younger your yours yourself youth "
        "zero zip zone zoo zoom"
    ).split()
)

# Preceding/following cues that strongly signal the adjacent token is an app, tab, window, or project name.
_ENTITY_PREV_1 = frozenset(
    "open opening launch launching close closing hide hiding quit quitting focus focusing show showing "
    "use using check inside into in on from at via".split()
)
_ENTITY_PREV_2 = frozenset({
    ("switch", "to"), ("go", "to"), ("move", "to"), ("back", "to"), ("return", "to"),
    ("open", "the"), ("open", "my"), ("open", "up"), ("close", "the"), ("in", "the"), ("on", "the"),
    ("inside", "the"), ("from", "the"), ("to", "the"),
})
_ENTITY_NEXT_1 = frozenset(
    "app application project window tab page canvas board doc document repo repository file browser "
    "editor panel workspace dashboard site website server client tool".split()
)

# Nouns after "micro" where "open micro <noun>" is genuinely "micro", not "my Chrome".
_MICRO_COMPOUNDS = frozenset(
    "usb sd sdxc service services scope wave soft phone chip processor controller economics biology "
    "gram second seconds meter meters lens sim hdmi management transaction transactions chrome".split()
)

_MAX_VOCAB = 256
_MAX_AX_ITEMS = 32


def _clean_item(raw: str) -> str:
    text = " ".join(str(raw).split()).strip(" \t\r\n.,;:!?\"'()[]{}<>")
    text = _BADGE_RE.sub("", text).strip()
    if text.lower().endswith(".app") and len(text) > 4:
        text = text[:-4].strip()
    return text


def _is_useful_vocab(item: str, *, allow_generic: bool = False) -> bool:
    if not item or len(item) < 2 or len(item) > 48:
        return False
    if _SECRET_RE.search(item):
        return False
    words = item.split()
    if len(words) > 4:
        return False
    if not any(c.isalpha() for c in item):
        return False
    low = item.lower()
    if not allow_generic and low in _GENERIC_UI:
        return False
    return True


def _distinctive_words(phrase: str) -> list[str]:
    """Pull distinctive single-word proper/brand tokens from a multi-word app, title, or note."""
    out = []
    for tok in re.findall(r"[A-Za-z][A-Za-z0-9'-]*", phrase):
        low = tok.lower()
        if len(low) < 5 or low in _GENERIC_UI or low in _FUNCTION_WORDS:
            continue
        if low in COMMON_WORDS and not any(c.isupper() for c in tok[1:]):
            continue
        out.append(tok)
    return out


def _extract_title_items(title: str) -> list[str]:
    """Split a window or browser tab title into clean entity segments and host names."""
    items: list[str] = []
    cleaned = _BADGE_RE.sub("", " ".join(title.split())).strip()
    if not cleaned:
        return items
    for idx, seg in enumerate(_TITLE_SEP_RE.split(cleaned)):
        seg = _clean_item(seg)
        if not seg:
            continue
        # Skip marketing/descriptive taglines after the main title (e.g. "Excalidraw | Hand-drawn look & feel").
        if idx > 0 and ("&" in seg or (len(seg.split()) >= 3 and sum(w[0].islower() for w in seg.split() if w) >= 2)):
            continue
        if _is_useful_vocab(seg):
            items.append(seg)
        for m in _URL_HOST_RE.finditer(seg):
            host = m.group(1)
            if len(host) >= 4 and host.lower() not in _GENERIC_UI and host.lower() not in COMMON_WORDS:
                items.append(host)
        for w in _distinctive_words(seg):
            items.append(w)
    return items


def _better_casing(old: str, new: str) -> bool:
    """Prefer TitleCase/CamelCase over all-lowercase when deduplicating vocab entries."""
    old_up = sum(c.isupper() for c in old)
    new_up = sum(c.isupper() for c in new)
    if old_up == 0 and new_up > 0 and not new.isupper():
        return True
    return False


def build_context_vocab(
    installed_apps=(),
    frontmost_app=None,
    window_title=None,
    tabs=(),
    ax_elements=None,
    memory_notes=(),
) -> list[str]:
    """Build a prioritized, deduplicated vocabulary from live desktop context."""
    vocab: list[str] = []
    seen: dict[str, int] = {}

    def add(raw: str, *, allow_generic: bool = False) -> bool:
        item = _clean_item(raw)
        if not _is_useful_vocab(item, allow_generic=allow_generic):
            return False
        key = item.lower()
        if key in seen:
            idx = seen[key]
            if _better_casing(vocab[idx], item):
                vocab[idx] = item
            return False
        if len(vocab) >= _MAX_VOCAB:
            return False
        seen[key] = len(vocab)
        vocab.append(item)
        return True

    def add_app(name: str) -> None:
        item = _clean_item(name)
        if not item:
            return
        add(item, allow_generic=True)
        # Also expose distinctive single words from multi-word app names ("Adobe Illustrator" -> "Illustrator",
        # "Google Chrome" -> "Chrome").
        parts = item.split()
        if len(parts) >= 2:
            for w in _distinctive_words(item):
                add(w)
            last = parts[-1]
            if len(last) >= 5 and last.lower() not in _GENERIC_UI and last.lower() not in COMMON_WORDS:
                add(last)

    # 1. Frontmost app, active window title, and open tabs (highest priority).
    if frontmost_app:
        add_app(str(frontmost_app))
    if window_title:
        for seg in _extract_title_items(str(window_title)):
            add(seg)
    for tab in (tabs or ()):
        if tab:
            for seg in _extract_title_items(str(tab)):
                add(seg)

    # 2. Installed apps.
    for app in (installed_apps or ()):
        if app:
            add_app(str(app))

    # 3. Salient proper/project terms from memory notes (accepts strings or {"text": ...} dicts).
    for note in (memory_notes or ()):
        text = note.get("text", "") if isinstance(note, dict) else str(note or "")
        if not text or _SECRET_RE.search(text):
            continue
        for m in _URL_HOST_RE.finditer(text):
            host = m.group(1)
            if len(host) >= 4 and host.lower() not in _GENERIC_UI and host.lower() not in COMMON_WORDS:
                add(host)
        for w in _distinctive_words(text):
            add(w)

    # 4. Concise AX element labels (never reading values or secure fields; capped to stay fast).
    if ax_elements:
        elems = ax_elements.values() if isinstance(ax_elements, dict) else ax_elements
        added_ax = 0
        for el in elems:
            if added_ax >= _MAX_AX_ITEMS or len(vocab) >= _MAX_VOCAB:
                break
            if isinstance(el, str):
                raw_names = (el,)
            elif isinstance(el, dict):
                role = str(el.get("role") or "")
                if "Secure" in role:
                    continue
                raw_names = (el.get("name"), el.get("title"))
            else:
                continue
            for raw in raw_names:
                if not raw:
                    continue
                s = _clean_item(str(raw))
                if not s or len(s) > 36 or len(s.split()) > 3:
                    continue
                # Skip plain common single-word UI labels from AX.
                if " " not in s and s.lower() in COMMON_WORDS:
                    continue
                if add(s):
                    added_ax += 1
                    break

    return vocab


@functools.lru_cache(maxsize=4096)
def phonetic_key(word: str) -> str:
    """Compact Metaphone-style consonant/vowel skeleton for fast English phonetic matching."""
    w = re.sub(r"[^a-z]", "", word.lower())
    if not w:
        return ""
    # Drop silent leading letters.
    for prefix, repl in (("kn", "n"), ("gn", "n"), ("pn", "n"), ("wr", "r"), ("ps", "s"), ("wh", "w")):
        if w.startswith(prefix) and len(w) > len(prefix):
            w = repl + w[len(prefix):]
            break

    out: list[str] = []
    n = len(w)
    i = 0
    while i < n:
        c = w[i]
        nxt = w[i + 1] if i + 1 < n else ""
        prev = w[i - 1] if i > 0 else ""

        if i == 0 and c in "aeiou":
            out.append(c.upper())
            i += 1
            continue
        if c in "aeiouy":
            i += 1
            continue
        if c == "x":
            out.append("Z" if i == 0 else "KS")
            i += 1
            continue
        if c == "p" and nxt == "h":
            out.append("F")
            i += 2
            continue
        if c == "s" and nxt == "h":
            out.append("X")
            i += 2
            continue
        if c == "s" and w[i:i + 3] == "sch":
            out.append("SK")
            i += 3
            continue
        if c == "c" and nxt == "h":
            out.append("K")
            i += 2
            continue
        if c == "c" and nxt == "k":
            out.append("K")
            i += 2
            continue
        if c in "tcs" and nxt == "i" and i + 2 < n and w[i + 2] in "ao":
            out.append("X")
            i += 2
            continue
        if c == "c":
            out.append("S" if (nxt and nxt in "eiy") else "K")
            i += 1
            continue
        if c == "q":
            out.append("KW" if nxt == "u" else "K")
            i += 2 if nxt == "u" else 1
            continue
        if c == "g" and nxt == "h":
            # Silent after vowel or before t ("light", "high").
            if (prev and prev in "aeiou") or (i + 2 < n and w[i + 2] == "t"):
                i += 2
            else:
                out.append("G")
                i += 2
            continue
        if c == "d" and nxt == "g" and i + 2 < n and w[i + 2] in "eiy":
            out.append("J")
            i += 2
            continue
        if c == "g":
            out.append("J" if (nxt and nxt in "eiy") else "G")
            i += 1
            continue
        if c == "w":
            # Keep w only before a vowel ("walk", "window"); drop trailing/diphthong glide ("draw", "snow").
            if nxt and nxt in "aeiou":
                out.append("W")
            i += 1
            continue
        if c == "h":
            if i == 0 or ((not prev or prev not in "aeiou") and (nxt and nxt in "aeiou")):
                out.append("H")
            i += 1
            continue
        if c == "z":
            out.append("S")
            i += 1
            continue
        out.append(c.upper())
        i += 1

    # Collapse adjacent duplicate symbols.
    joined = "".join(out)
    dedup: list[str] = []
    for ch in joined:
        if not dedup or dedup[-1] != ch:
            dedup.append(ch)
    return "".join(dedup)


def _edit_distance(a: str, b: str, limit: int = 8) -> int:
    """Bounded Levenshtein distance between two short strings."""
    if a == b:
        return 0
    la, lb = len(a), len(b)
    if abs(la - lb) > limit:
        return limit + 1
    if la > lb:
        a, b = b, a
        la, lb = lb, la
    prev = list(range(la + 1))
    for j in range(1, lb + 1):
        bj = b[j - 1]
        cur = [j]
        row_min = j
        for i in range(1, la + 1):
            cost = 0 if a[i - 1] == bj else 1
            v = min(prev[i] + 1, cur[i - 1] + 1, prev[i - 1] + cost)
            cur.append(v)
            if v < row_min:
                row_min = v
        if row_min > limit:
            return limit + 1
        prev = cur
    return prev[-1]


def _lcp(a: str, b: str) -> int:
    n = min(len(a), len(b))
    i = 0
    while i < n and a[i] == b[i]:
        i += 1
    return i


def _prepare_vocab(vocab: list[str]):
    """Build lightweight indices over vocab for sub-millisecond matching."""
    exact_words: set[str] = set()
    singles: list[tuple[str, str, str, int]] = []  # (display, lower, pk, priority)
    single_seen: set[str] = set()
    phrases: list[tuple[str, tuple[str, ...], int]] = []  # (display, lower_words, priority)
    phrase_seen: set[tuple[str, ...]] = set()
    has_chrome = False

    def add_single(disp: str, prio: int) -> None:
        low = disp.lower()
        exact_words.add(low)
        if len(low) < 5 or low in single_seen or not _WORD_RE.match(disp):
            return
        pk = phonetic_key(low)
        if not pk:
            return
        single_seen.add(low)
        singles.append((disp, low, pk, prio))

    for idx, raw in enumerate(vocab or ()):
        if not raw:
            continue
        item = _clean_item(str(raw))
        if not item:
            continue
        low = item.lower()
        if low in ("chrome", "google chrome"):
            has_chrome = True
        words = item.split()
        if len(words) == 1:
            add_single(item, idx)
        else:
            lw = tuple(w.lower() for w in words)
            for w in lw:
                exact_words.add(w)
            if 2 <= len(lw) <= 3 and lw not in phrase_seen:
                phrase_seen.add(lw)
                phrases.append((item, lw, idx))
            # Expose distinctive component words ("Adobe Illustrator" -> "Illustrator", "Google Chrome" -> "Chrome").
            for w in words:
                wl = w.lower()
                if len(wl) >= 5 and wl not in _GENERIC_UI and wl not in COMMON_WORDS:
                    add_single(w, idx)

    by_bucket: dict[str, list[tuple[str, str, str, int]]] = {}
    for entry in singles:
        _, low, pk, _ = entry
        for key in {pk[0], low[0].upper()}:
            by_bucket.setdefault(key, []).append(entry)

    exact_join: dict[str, str] = {}
    for disp, low, _, _ in singles:
        if len(low) >= 6:
            exact_join.setdefault(low, disp)

    return exact_words, by_bucket, phrases, exact_join, has_chrome


def _is_entity_context(words_low: list[str], pos: int) -> bool:
    if pos > 0 and words_low[pos - 1] in _ENTITY_PREV_1:
        return True
    if pos > 1 and (words_low[pos - 2], words_low[pos - 1]) in _ENTITY_PREV_2:
        return True
    if pos + 1 < len(words_low) and words_low[pos + 1] in _ENTITY_NEXT_1:
        return True
    return False


def _score_word_match(w: str, pk_w: str, cand: tuple[str, str, str, int], in_entity_ctx: bool) -> float | None:
    _, v_low, pk_v, _ = cand
    # Avoid rewriting a plain word ("session") into a numbered session/branch id ("session-12").
    if any(c.isdigit() for c in v_low) and [c for c in w if c.isdigit()] != [c for c in v_low if c.isdigit()]:
        return None
    max_len = max(len(w), len(v_low))
    if abs(len(w) - len(v_low)) > max(3, len(v_low) // 3):
        return None
    if pk_w[0] != pk_v[0] and w[0] != v_low[0]:
        return None

    p_max = max(len(pk_w), len(pk_v), 1)
    p_dist = _edit_distance(pk_w, pk_v, limit=max(2, p_max // 2))
    p_sim = 1.0 - p_dist / p_max
    if p_sim < 0.70:
        return None

    r_dist = _edit_distance(w, v_low, limit=max(4, max_len // 2))
    r_sim = 1.0 - r_dist / max_len
    if r_sim < 0.55:
        return None

    lcp = _lcp(w, v_low)
    lcp_ratio = lcp / max_len

    # Stricter threshold when the target vocab word is itself a common English noun (e.g. Notes, Finder, Preview).
    if v_low in COMMON_WORDS:
        ok = (p_dist == 0 and r_sim >= 0.75) or (in_entity_ctx and p_sim >= 0.85 and r_sim >= 0.72 and lcp >= 3)
    elif not in_entity_ctx and r_sim < 0.88:
        # A real word like "illustration" or "Excalibur" is left alone unless it sits where an app or project name goes.
        ok = False
    else:
        ok = (
            # Strong phonetic skeleton match (e.g. "Excalibur" -> "Excalidraw", "excalidra" -> "Excalidraw").
            (p_sim >= 0.80 and r_sim >= 0.55 and (lcp >= 4 or r_sim >= 0.72 or (p_dist == 0 and r_sim >= 0.65 and in_entity_ctx)))
            # Strong shared stem + phonetic match (e.g. "illustra" / "illustration" -> "Illustrator").
            or (lcp >= 6 and lcp_ratio >= 0.65 and p_sim >= 0.70 and r_sim >= 0.65)
            # Tight entity-context match for shorter distinctive names ("open figmo" -> "open Figma").
            or (in_entity_ctx and p_sim >= 0.78 and r_sim >= 0.66 and lcp >= 3)
        )
    if not ok:
        return None
    return 0.50 * p_sim + 0.35 * r_sim + 0.15 * lcp_ratio


def correct_transcript(text: str, vocab: list[str]) -> tuple[str, list[tuple[str, str]]]:
    """Conservatively correct STT misses in `text` using `vocab` in < 2 ms.

    Returns (corrected_text, replacements) where replacements is a list of (original, replacement) pairs.
    """
    if not text or not text.strip():
        return text, []

    spans = _TOKEN_RE.findall(text)
    word_idx = [i for i, tok in enumerate(spans) if _WORD_RE.match(tok)]
    if not word_idx:
        return text, []

    exact_words, by_bucket, phrases, exact_join, has_chrome = _prepare_vocab(vocab)
    words_low = [spans[i].lower() for i in word_idx]
    repl_entries: list[tuple[int, str, str]] = []  # (word_pos, original, replacement)
    consumed: set[int] = set()  # indices into word_idx already rewritten

    # Pass 0: High-confidence spoken homophone ("open micro" -> "open my Chrome").
    if "micro" not in exact_words:
        for pos, w in enumerate(words_low):
            if w != "micro":
                continue
            prev1 = words_low[pos - 1] if pos > 0 else ""
            prev2 = (words_low[pos - 2], words_low[pos - 1]) if pos > 1 else ("", "")
            nxt1 = words_low[pos + 1] if pos + 1 < len(words_low) else ""
            if nxt1 in _MICRO_COMPOUNDS:
                continue
            triggered = (prev1 == "open") or (has_chrome and (prev1 == "launch" or prev2 in (("switch", "to"), ("go", "to"))))
            if triggered:
                si = word_idx[pos]
                orig = spans[si]
                spans[si] = "my Chrome"
                repl_entries.append((pos, orig, "my Chrome"))
                consumed.add(pos)

    # Pass 1A: 2-word split-token joins ("moon walk" -> "Moonwalk", "excali draw" -> "Excalidraw").
    if exact_join:
        pos = 0
        while pos + 1 < len(word_idx):
            if pos in consumed or (pos + 1) in consumed:
                pos += 1
                continue
            si0, si1 = word_idx[pos], word_idx[pos + 1]
            # Only join adjacent words separated by plain whitespace.
            if si1 == si0 + 2 and spans[si0 + 1].isspace():
                w0, w1 = words_low[pos], words_low[pos + 1]
                if w0 not in _FUNCTION_WORDS and w1 not in _FUNCTION_WORDS:
                    joined = w0 + w1
                    hit = exact_join.get(joined)
                    if not hit and len(joined) >= 7 and (w0 not in COMMON_WORDS or w1 not in COMMON_WORDS):
                        pk_j = phonetic_key(joined)
                        if pk_j:
                            best_score, best_disp = -1.0, None
                            for cand in by_bucket.get(pk_j[0], ()):
                                _, v_low, pk_v, _ = cand
                                if len(v_low) < 7 or v_low in COMMON_WORDS or any(c.isdigit() for c in v_low):
                                    continue
                                p_dist = _edit_distance(pk_j, pk_v, limit=1)
                                r_dist = _edit_distance(joined, v_low, limit=2)
                                if p_dist <= 1 and r_dist <= 2:
                                    sc = 1.0 - r_dist / max(len(joined), len(v_low))
                                    if sc > best_score:
                                        best_score, best_disp = sc, cand[0]
                            hit = best_disp
                    if hit:
                        orig = spans[si0] + spans[si0 + 1] + spans[si1]
                        spans[si0] = hit
                        spans[si0 + 1] = ""
                        spans[si1] = ""
                        repl_entries.append((pos, orig, hit))
                        consumed.add(pos)
                        consumed.add(pos + 1)
                        pos += 2
                        continue
            pos += 1

    # Pass 1B: Multi-word vocab phrases ("Adobe Illustra" -> "Adobe Illustrator", "Google Crome" -> "Google Chrome").
    if phrases:
        for disp, lw, _ in phrases:
            k = len(lw)
            for pos in range(len(word_idx) - k + 1):
                if any((pos + d) in consumed for d in range(k)):
                    continue
                window = tuple(words_low[pos:pos + k])
                if window == lw:
                    continue
                # Verify words are contiguous whitespace-separated tokens.
                s_indices = [word_idx[pos + d] for d in range(k)]
                if any(s_indices[d + 1] != s_indices[d] + 2 or not spans[s_indices[d] + 1].isspace() for d in range(k - 1)):
                    continue
                exact_count = sum(1 for a, b in zip(window, lw) if a == b)
                if exact_count < k - 1:
                    continue
                # Exactly one word differs; verify it is a strong phonetic match and not an unrelated common word.
                diff_i = next(d for d in range(k) if window[d] != lw[d])
                w_diff, v_diff = window[diff_i], lw[diff_i]
                if len(w_diff) < 4 or len(v_diff) < 4:
                    continue
                if w_diff in COMMON_WORDS and phonetic_key(w_diff) != phonetic_key(v_diff):
                    continue
                pk_w, pk_v = phonetic_key(w_diff), phonetic_key(v_diff)
                if not pk_w or not pk_v:
                    continue
                cand_tuple = (disp, v_diff, pk_v, 0)
                if _score_word_match(w_diff, pk_w, cand_tuple, True) is not None or (
                    pk_w == pk_v and _edit_distance(w_diff, v_diff, limit=2) <= 2
                ):
                    orig = "".join(spans[s_indices[0]:s_indices[-1] + 1])
                    spans[s_indices[0]] = disp
                    for j in range(s_indices[0] + 1, s_indices[-1] + 1):
                        spans[j] = ""
                    repl_entries.append((pos, orig, disp))
                    for d in range(k):
                        consumed.add(pos + d)

    # Pass 2: Single-word conservative phonetic + prefix/edit matching.
    if by_bucket:
        for pos, w in enumerate(words_low):
            if pos in consumed or len(w) < 4 or w in exact_words or w in COMMON_WORDS:
                continue
            pk_w = phonetic_key(w)
            if not pk_w:
                continue
            cands = by_bucket.get(pk_w[0], ())
            alt = by_bucket.get(w[0].upper(), ())
            if not cands and not alt:
                continue
            pool = cands if (not alt or w[0].upper() == pk_w[0]) else list(cands) + [c for c in alt if c not in cands]
            in_ctx = _is_entity_context(words_low, pos)
            best_key = None
            best_disp = None
            for cand in pool:
                score = _score_word_match(w, pk_w, cand, in_ctx)
                if score is not None:
                    rank = (round(score, 4), -cand[3])
                    if best_key is None or rank > best_key:
                        best_key = rank
                        best_disp = cand[0]
            if best_disp is not None:
                si = word_idx[pos]
                orig = spans[si]
                spans[si] = best_disp
                repl_entries.append((pos, orig, best_disp))
                consumed.add(pos)

    if not repl_entries:
        return text, []
    repl_entries.sort(key=lambda r: r[0])
    return "".join(spans), [(orig, repl) for _, orig, repl in repl_entries]


def format_vocab_hint(vocab: list[str], limit: int = 16) -> str:
    """Compact 1-line context vocabulary hint for the planner prompt, or empty string if none."""
    if not vocab or limit <= 0:
        return ""
    items: list[str] = []
    seen: set[str] = set()
    for raw in vocab:
        if not raw:
            continue
        item = _clean_item(str(raw))
        if not item or len(item) > 48:
            continue
        key = item.lower()
        if key in seen or key in _GENERIC_UI:
            continue
        seen.add(key)
        items.append(item)
        if len(items) >= limit:
            break
    if not items:
        return ""
    return "Context names: " + ", ".join(items)
