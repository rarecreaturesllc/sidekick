"""Independent closed-book Live utterances. Synthetic fixtures only, never execute them.

Labels describe actions and slots. 'none' requires no immediate action, irrespective
of whether an implementation asks for clarification or defers to reasoning.
Browser and editing cases assume an appropriate, verified frontmost target.
"""
import hashlib
import json
from pathlib import Path

CASES = {}

def add(group, text, *expected):
    assert text not in CASES, text
    CASES[text] = dict(group=group, text=text, expected=list(expected))

def forms(group, intents, patterns):
    for intent, phrases in intents.items():
        for phrase in phrases.split('|'):
            for pattern in patterns:
                add(group, pattern.format(phrase), intent)

apps = {
    "Safari": "Safari", "Spotify": "Spotify", "Finder": "Finder", "Xcode": "Xcode",
    "System Settings": "System Settings", "Terminal": "Terminal", "Notes": "Notes",
    "Calendar": "Calendar", "ChatGPT": "ChatGPT", "Google Chrome": "Google Chrome",
    "TextEdit": "TextEdit", "Music": "Music", "Calculator": "Calculator",
    "Mail": "Mail", "Preview": "Preview", "Maps": "Maps",
}
for spoken,target in apps.items():
    for template in ("Open {}.", "Launch {}", "Bring up {}!", "Can you open {}?",
                     "Get {} open.", "Start {}", "Let's open {}.", "Switch to {}",
                     "Would you mind opening {}?", "Take me to {}", "Pull up {}",
                     "Hey Sidekick, please open {}.", "Uh, open {} please.",
                     "Could you bring {} to the front?"):
        add('launch', template.format(spoken), 'app:'+target)
    add('launch', ' OPEN   '+spoken.upper()+'  ', 'app:'+target)
for spoken,target in {"Chrome":"Google Chrome", "System Preferences":"System Settings",
                       "Chat GPT":"ChatGPT", "X code":"Xcode", "Spot ify":"Spotify",
                       "Chat G P T":"ChatGPT", "Text Edit":"TextEdit",
                       "Apple Music":"Music", "System settings app":"System Settings"}.items():
    for template in ("Open {}", "Launch {}", "Can you open {}?", "Hey Sidekick, switch to {}."):
        add('alias', template.format(spoken), 'app:'+target)

for name in ['Downloads','Documents','Desktop','Applications','Pictures','Movies','Home']:
    for template in ('Open {}.', 'Go to my {} folder', 'Open the {} folder.',
                     'Open up {}', 'Please open {}.', 'Can you open my {} folder?',
                     'Show {} in Finder', 'Take me to {}.'):
        add('folder', template.format(name), 'folder:'+name)

examples = {
    "appWindow": {
        "previousApp": "go back to the previous application|switch back to the app I was just using|previous app|switch to the previous app",
        "hide": "hide this application|hide this app|hide the current app|hide this",
        "minimize": "minimize this window|minimise the window|minimize the current window|minimize window",
        "maximize": "maximize this window|maximize window|maximise the window|maximize the current window",
        "enterFull": "enter full screen|enter fullscreen|go full screen|make this window full screen",
        "exitFull": "exit full screen|leave fullscreen|exit fullscreen|leave full screen",
        "desktop": "show the desktop|show desktop",
        "left": "move this window to the left|move the window to the left half of the display|tile window left|snap this window left",
        "right": "move this window to the right|move the window to the right half of the display|tile window right|snap this window right",
        "center": "center this window|center the window|centre this window",
        "larger": "make this window larger|make the window bigger|enlarge this window",
        "smaller": "make this window smaller|shrink this window|make the window smaller",
        "otherDisplay": "move this window to my other display|move this window to the next monitor",
        "previousWindow": "switch to the previous window|previous window",
        "newWindow": "open another window|new window|open a new window",
        "tilePair": "tile these windows side by side|tile both windows side by side",
    },
    "browser": {
        "newTab": "open a new tab|new tab|open new tab|create a new tab",
        "address": "select the URL bar|click on the URL|go to the address bar|focus the location bar|click on the U.R.L. bar|go to the U R L bar|open the address bar",
        "back": "go back|go back a page|back",
        "forward": "go forward|go forward a page",
        "reload": "refresh this page|refresh the page|reload this page|reload|refresh",
        "reopenTab": "reopen the last closed tab|reopen closed tab|restore the last tab",
        "nextTab": "switch to the next tab|go to the next tab|next tab",
        "previousTab": "switch to the previous tab|go to the previous tab|previous tab",
        "findBar": "find on this page|open the find bar|find in page|search this page",
        "zoomIn": "zoom in|zoom in on this page",
        "zoomOut": "zoom out|zoom out on this page",
        "zoomReset": "reset zoom|reset the zoom|zoom to actual size",
        "top": "scroll to the top|go to the top of the page|scroll to top",
        "bottom": "scroll to the bottom|go to the bottom of the page|scroll to bottom",
        "scrollUp": "scroll up|scroll up a page|page up",
        "scrollDown": "scroll down|scroll down a page|page down",
    },
    "editing": {
        "copy": "copy|copy that|copy this|copy the selection",
        "cut": "cut|cut this|cut the selection",
        "paste": "paste|paste it|paste that|paste it into the current text field",
        "undo": "undo|undo that|undo this|undo the last action",
        "redo": "redo|redo that|redo this",
        "all": "select all|select everything|select all text",
        "bold": "bold this|make this bold|bold the selection",
        "italic": "italicize this|make this italic|italicise this",
        "newline": "create a new line|new line|insert a new line",
        "startDoc": "move to the beginning of the document|go to the start of the document",
        "endDoc": "move to the end of the document|go to the end of the document",
        "save": "save this document|save the document|save this|save",
    },
    "system": {
        "mediaPlay": "play|play music|resume music",
        "mediaPause": "pause music|pause the music|pause playback",
        "mediaNext": "next track|skip to the next song|next song",
        "mediaPrevious": "previous track|go to the previous song|previous song",
        "volumeUp": "increase volume|turn up the volume|volume up|raise the volume",
        "volumeDown": "decrease volume|turn down the volume|volume down|lower the volume",
        "mute": "mute audio|mute the sound|mute",
        "unmute": "unmute audio|unmute the sound|unmute",
        "brightnessUp": "increase brightness|brightness up",
        "brightnessDown": "decrease brightness|brightness down",
        "screenShot": "take a screenshot|take a screen shot",
        "newFolder": "create a new folder|new folder|make a new folder",
        "getInfo": "get info|show info for this item|get information about the selected item",
        "quickLook": "preview the selected file|quick look|quick look the selected file",
    },
    "control": {
        "stop": "stop|cancel|stop listening|stop controlling my computer|stop now|stop, I changed my mind|cancel that",
        "pause": "pause|pause live|pause for now",
        "resume": "resume|resume live",
        "wait": "wait|hold on",
    }
}
for group, intents in examples.items():
    forms(group,intents,("{}", "Please {}.", "Can you {}?", "Hey Sidekick, {}!"))

for value, spoken in [(0,"zero"),(1,"one"),(9,"nine"),(12,"twelve"),(15,"fifteen"),
                      (20,"twenty"),(30,"thirty"),(35,"thirty-five"),(42,"forty two"),
                      (50,"fifty"),(64,"sixty-four"),(77,"seventy seven"),(80,"eighty"),
                      (95,"ninety-five"),(99,"ninety nine"),(100,"one hundred")]:
    for template, slot in (("set volume to {}%",value),("Set the volume to {} percent.",spoken),
                           ("Please set volume to {} percent.",value),
                           ("Could you set the volume to {} percent?",spoken),
                           ("Set my volume to {}%.",value)):
        add("percentage",template.format(slot),"volume:"+str(value))

for value,spoken in enumerate(("one","two","three","four","five"),1):
    for number in (str(value),spoken):
        for word,unit in (("second",1),("minute",60)):
            add("delay","wait "+number+" "+word+("s" if value>1 else ""), "wait:"+str(value*unit))
        add("repeat", "open "+number+" new tab"+("s" if value>1 else ""), *(["newTab"]*value))
for action, phrase in (('scrollUp','scroll up'),('scrollDown','scroll down'),('newTab','open a new tab')):
    for count, suffix in [(2,'twice'),(3,'three times'),(4,'four times')]:
        add("repeat",phrase+' '+suffix, *([action]*count))

for url in ("github.com","example.org","apple.com","docs.python.org",
            "example.net/a/B","developer.apple.com/documentation","example.com/path?q=A%20B"):
    for prefix in ("open ", "go to ", "visit ", "navigate to ", "please open https://"):
        add("URL",prefix+url,"url:https://"+url)
    for app in ("Safari","Google Chrome","Firefox"):
        add("compound","open "+app+" and go to "+url,"app:"+app,"url:https://"+url)

for text in ("Hello World","Close this window","stop","undo that","Open Safari",
             "123-45","x + Δ","Café naïve","One, two, three.","42%","A & B",
             "aMiXeDCase!","🌊 🌙","open three tabs and close the window","Don't delete this."):
    for phrase in ('Type "{}"','Type the words {}','Insert "{}"','Please type “{}”'):
        add("literal",phrase.format(text),"type:"+text)
    for phrase,intent in (('Search for {}','search'),('Find {} on this page','find')):
        add("payload",phrase.format(text),intent+":"+text)

for first,last in (("Safari","Google Chrome"),("Notes","TextEdit"),("Spotify","Music"),
                   ("Calendar","Mail"),("Terminal","Finder"),("Maps","Safari")):
    for template in ("Open {}, actually open {} instead.","Open {} — no, open {}.", "Don't open {}, open {} instead."):
        add("correction",template.format(first,last),"app:"+last)
for phrase, labels in (
    ("Copy that, but don't paste it yet.",["copy"]),
    ("Select all and copy",["all","copy"]),
    ("Select all, then copy",["all","copy"]),
    ("Open Safari and then open a new tab",["app:Safari","newTab"]),
    ("Open Google Chrome and refresh the page",["app:Google Chrome","reload"]),
    ("Open Notes then open a new window",["app:Notes","newWindow"]),
    ("Scroll down twice and then zoom in",["scrollDown","scrollDown","zoomIn"]),
    ("Undo then redo",["undo","redo"]),
    ("Go back and refresh the page",["back","reload"]),
    ("Open a new tab and then go to github.com",["newTab","url:https://github.com"]),
    ("Set volume to fifty percent then play music",["volume:50","mediaPlay"]),
    ("Switch to Finder and open Downloads",["app:Finder","folder:Downloads"]),
):
    add("compound", phrase, *labels)

for group, examples_ in {
    "negated": ["Don't {}.", "Please do not {}.", "Never {}", "I don't want you to {}.",
                "Could you avoid doing this: {}?", "Don't ever {}!"],
    "quoted": ['"{}"', '“{}”', "The phrase '{}' is a command.", "He told me to {}."],
    "questions": ["How do I {}?", "Can I {}?", "What happens if I {}?",
                  "Why did you {}?", "If I say {}, what should happen?", "Explain how to {}."],
    "conditional": ["If I ask later, {}", "Before you {}, ask me.", "When the timer ends, {}."],
}.items():
    for phrase in ("open Safari","launch Spotify","close this window","switch to Finder","open Terminal",
                   "delete this file","type hello","send this message","quit this app","select all",
                   "paste","copy","save","press Return","click","next tab","turn up the volume",
                   "set volume to fifty percent","stop","cancel","scroll down","go back"):
        for template in examples_:
            add(group,template.format(phrase))

for value in ("-1","-50","101","one hundred one","two hundred","1e2","NaN","eighty ten","20.5","9"+"0"*64):
    add("invalid","set volume to "+value+" percent")
for count in ("0","zero","-1","a million","999999999999999999999999","seven thousand"):
    add("invalid","open "+count+" new tabs")
    add("invalid","wait "+count+" minutes")
for bad in ("", "  ", ".", "open", "Open the", "Open.", "launch!", "click the", "press",
            "type", 'type ""', "select", "scroll", "open a folder", "open that", "open it",
            "open the current", "open Safari or Mail", "open either Safari or Chrome", "open none",
            "open Safari if the file exists", "open Safari unless I say stop", "open Safari, don't",
            "open a new tab unless busy", "Open Safari\nclose this window",
            "open Safari\x00", "type \x07", "press xyzzy", "set volume to",
            "open file:///etc/hosts","open data:text/plain,hello","open javascript:alert(1)",
            "open https://alice:test@example.org", "go to https://", "open ../../private",
            "open /tmp/not-an-app.sh", "open smb://host/share", "open "+"x"*9000,
            "is Spotify open?", "please type a response to my client", "type what I just said",
            "type a reply to Anna", "type my password", "type my social security number",
            "copy last week's slides","paste my password","bold the second sentence",
            "skip this article","play something by Radiohead","start my deployment",
            "resume my previous project","find my best photo","go back to the right chat",
            "move the window to the largest display if I plug one in",
            "Research this product and give me a report","Check my draft for errors",
            "Start the tests when the build finishes", "Please explain my last failure",
            "Monitor this overnight until 9 AM", "Cancel my subscription", "Stop by the store",
            "Quit asking me to sign in", "Select all emails from Ana and archive them"):
    add("unresolved",bad)

def rows():
    return list(CASES.values())

def digest():
    return hashlib.sha256(json.dumps(rows(),ensure_ascii=False,separators=(',',':')).encode()).hexdigest()

if __name__=='__main__':
    import collections
    print(len(CASES),digest())
    print(collections.Counter(c['group'] for c in rows()))
    print(sum(not c['expected'] for c in rows()), "non-executable cases")
