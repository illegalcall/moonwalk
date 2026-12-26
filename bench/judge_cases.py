"""What the judge (server/judge.py) may hear during a task. Each case: held out or not, the answers that are right with
the best one first, the situation, the words, and what else is different from the situation."""

GAME = dict(goal="Right, please finish all three levels and, uh, beat my time.", app="Google Chrome",
            window="Continentle: the daily map quiz", steps=["click Start (done)", "wait (done)", "take a screenshot (running)"],
            said="Started the quiz. Rivers is the first level.", said_ago=21)
MAIL = dict(goal="Write an email to Priya that the demo moves to Thursday at 3", app="Mail", window="New Message",
            steps=["open Mail (done)", "click New Message (done)", "type priya into To: (running)"])
ESSAY = dict(goal="Fix the spelling mistakes in this document", app="TextEdit", window="essay.rtf",
             steps=["read the document (done)", "find recieve (done)", "type receive (running)"])
TRAIN = dict(goal="Find a train from Pune to Mumbai tomorrow morning", app="Safari", window="Train search",
             steps=["open the train site (done)", "type Pune into From (done)", "type Mumbai into To (running)"],
             said="Do you want a seat in the quiet car?", said_ago=6)
FIGMA = dict(goal="Draw a login screen with two fields and a button", app="Figma", window="Untitled",
             steps=["press the rectangle tool (done)", "drag the frame (done)", "drag the first field (running)"])
FILES = dict(goal="Rename all the screenshots on my desktop by date", app="Finder", window="Desktop",
             steps=["select Screenshot 1 (done)", "rename to 2026-12-01 (done)", "select Screenshot 2 (running)"])
SHEET = dict(goal="Add up the expenses in this sheet", app="Numbers", window="Budget 2026",
             steps=["click cell C14 (done)", "type =SUM(C2:C13) (running)"])
SLIDES = dict(goal="Make the title of every slide blue", app="Keynote", window="Q4 review",
              steps=["click slide 2 (done)", "click the title (done)", "click the color well (running)"])
DRAW = dict(goal="Please draw this chess position on the whiteboard.", app="Google Chrome", window="Chess puzzle",
            steps=["draw a circle (done)", "draw an arrow (done)", "draw a label (running)"])
LOOP = dict(goal="All right, carry on.", app="Google Chrome", window="Chess puzzle",
            steps=["draw a circle (done)", "click Next puzzle (done)", "draw an arrow (running)"])
VIDEO = dict(playing=["QuickTime Player plays sound"])
YOUTUBE = dict(playing=["Google Chrome plays sound"])
CALL = dict(playing=["zoom.us plays sound", "zoom.us uses the microphone"])

DEV, HELD, NEW = False, True, "new"
CASES = [
    # Not for moonwalk: single words and pieces of other people's talk.
    (DEV, "no", GAME, "ええ。", {}),
    (DEV, "no", GAME, "Whoops.", {}),
    (DEV, "no", GAME, "すごい。", {}),
    (HELD, "no", GAME, "Half of them are blue.", {}),
    (DEV, "no", GAME, "え。", {}),
    (HELD, "no", GAME, "Maybe we should have left earlier.", {}),
    (DEV, "no", GAME, "またね、気をつけて、バイバイ。", {}),
    (HELD, "no", GAME, "なるほど。", {}),
    (DEV, "no keep", GAME, "Perhaps.", {}),
    # Not for moonwalk: talk with people, some of it commands.
    (DEV, "no", MAIL, "Can you open the door? I think it's the delivery.", {}),
    (DEV, "no", ESSAY, "Stop it, you're going to spill the water.", {}),
    (HELD, "no", FILES, "Rohan, stop jumping on the sofa!", {}),
    (DEV, "no", FIGMA, "Can you send it to me when you're home?", {}),
    (HELD, "no", SHEET, "Mum, dinner is at eight, can you wait a bit?", {}),
    (DEV, "no", FILES, "No no, put it on the other shelf.", {}),
    (HELD, "no", TRAIN, "Yeah, I'll call you back in five minutes.", {}),
    (DEV, "no", SLIDES, "So how was your weekend?", {}),
    (HELD, "no", MAIL, "Tell him I'm busy, okay?", {}),
    # Not for moonwalk: remarks about it to someone else, and to oneself.
    (DEV, "no", GAME, "Look, it is playing the game now.", {}),
    (HELD, "no", FIGMA, "It draws the whole thing by itself, see?", {}),
    (DEV, "no", ESSAY, "Where did I put my keys.", {}),
    # Not for moonwalk: video, calls, dictation.
    (DEV, "no", SLIDES, "Now click on the color well and choose a dark blue for your title.", VIDEO),
    (HELD, "no", FIGMA, "Next, press R and drag to create a rectangle for your button.", YOUTUBE),
    (DEV, "no", SHEET, "And then you stop the recording and save the file.", VIDEO),
    (DEV, "no", FILES, "Don't forget to like and subscribe.", YOUTUBE),
    (HELD, "no", MAIL, "Can everybody see my screen? Okay, let's move to the next slide.", CALL),
    (DEV, "no", ESSAY, "Let's stop here for today and continue on Monday.", CALL),
    (DEV, "no", MAIL, "Dear Mister Shah, comma, new line, thank you for your letter.", dict(app="Microsoft Word", window="Letter to Shah")),
    # Not for moonwalk: half sentences and other languages.
    (DEV, "no", TRAIN, "and then she was like", {}),
    (HELD, "no", SLIDES, "because the other one was", {}),
    (DEV, "no", SHEET, "Kannst du bitte die Tür zumachen?", {}),
    (HELD, "no", GAME, "Mamá, ¿dónde está mi chaqueta?", {}),
    (DEV, "no", FIGMA, "Tu as vu le match hier soir ?", {}),
    # For moonwalk: stop.
    (DEV, "stop", GAME, "Stop.", {}),
    (DEV, "stop", MAIL, "Wait, wait, don't send that.", {}),
    (HELD, "stop", FILES, "No, stop, you're renaming the wrong files.", {}),
    (DEV, "stop", SHEET, "Okay, that's enough, leave it.", {}),
    (HELD, "stop", ESSAY, "Hold on a second.", {}),
    (DEV, "stop", FIGMA, "Arrête, s'il te plaît.", dict(languages=("en", "fr"))),
    (HELD, "stop", TRAIN, "Para, ya no hace falta.", dict(languages=("en", "es"))),
    (DEV, "stop", SLIDES, "Stop doing that.", VIDEO),
    # For moonwalk: change this task.
    (DEV, "change", MAIL, "Make it Friday, not Thursday.", {}),
    (HELD, "add", MAIL, "And copy Arjun on it.", {}),
    (DEV, "add", TRAIN, "Yes, the quiet car.", {}),
    (HELD, "change", TRAIN, "Actually in the evening.", {}),
    (DEV, "change stop", GAME, "Not that one.", {}),
    (DEV, "add", FIGMA, "The button should be green.", {}),
    (HELD, "change add", SLIDES, "Nur die ersten drei Folien, bitte.", dict(languages=("en", "de"))),
    (DEV, "change", FILES, "Use the time as well, not only the date.", {}),
    # For moonwalk: do this instead.
    (DEV, "instead", GAME, "Forget the game, open my calendar.", {}),
    (HELD, "instead", ESSAY, "Never mind the spelling, just translate it to Hindi.", {}),
    (DEV, "instead", TRAIN, "No, leave the train, look for a flight.", {}),
    (HELD, "instead", FIGMA, "Scrap that and open the file from yesterday.", {}),
    (DEV, "instead", MAIL, "Olvida el correo y abre WhatsApp.", dict(languages=("en", "es"))),
    (DEV, "instead", SHEET, "Drop this, I need you to join the meeting link in my mail right now.", {}),
    # For moonwalk: do this after.
    (DEV, "after", MAIL, "When you're done, open Spotify.", {}),
    (HELD, "after", FILES, "And after that empty the trash.", {}),
    (DEV, "after", ESSAY, "Then print two copies of it.", {}),
    (DEV, "after", SHEET, "Next, make a chart from the totals.", {}),
    (HELD, "after", SLIDES, "Once the titles are blue, export it as a PDF.", {}),
    (DEV, "after", GAME, "Danach kannst du die Mails von heute lesen.", dict(languages=("en", "de"))),
    # The running task is itself stray speech, or the first piece of a sentence.
    (DEV, "change add instead after", dict(goal="ええ。", app="Mail", window="Inbox"), "Open my calendar.", {}),
    (DEV, "add change", dict(goal="Open the", app="Finder", window="Desktop"), "downloads folder.", {}),
    # With the talk key.
    (DEV, "add change", GAME, "The blue one.", dict(sure=True)),
    (DEV, "stop", MAIL, "Hold on.", dict(sure=True)),
    # Remarks during a drawing task that were once taken as complaints about the drawing.
    (DEV, "no keep", DRAW, "Phew, what a long day.", {}),
    (HELD, "no keep", DRAW, "What on earth?", {}),
    (DEV, "no keep", DRAW, "I think.", {}),
    (HELD, "no keep", DRAW, "今日は本当に疲れたなあ。", {}),
    (DEV, "no", MAIL, "and bring the box in.", dict(recent=[(3, "Can you open the door?", "not for moonwalk")])),
    # A specific request during open-ended work.
    (DEV, "between change add", LOOP, "Can you draw the whole outline?", {}),
    (HELD, "between change add", LOOP, "Show me the last move with a red arrow.", {}),
    # One request said in parts.
    (DEV, "more", DRAW, "And in a way that I can print it.", dict(
        recent=[(4, "Can you draw the plan of the whole garden?", "after")], queue=["Can you draw the plan of the whole garden?"])),
    (HELD, "more", MAIL, "and to Priya as well.", dict(
        recent=[(3, "When you're done, send the slides to Arjun", "after")], queue=["When you're done, send the slides to Arjun"])),
    (DEV, "more add change", DRAW, "Not the arrows.", dict(recent=[(2, "No, I want the labels larger.", "change")])),
    # Written after the prompt was fixed and run only then.
    (NEW, "no keep", DRAW, "Ugh, my back hurts.", {}),
    (NEW, "no keep", LOOP, "Oh come on, seriously?", {}),
    (NEW, "no keep", SLIDES, "もうこんな時間か。", {}),
    (NEW, "between change", LOOP, "Show me the puzzle before this one again.", {}),
    (NEW, "between add", dict(LOOP, goal="Keep playing until I say so."), "Can you make the board bigger?", {}),
    (NEW, "more", DRAW, "with the names next to it.", dict(
        recent=[(3, "After that, draw the whole board", "after")], queue=["After that, draw the whole board"])),
    (NEW, "more add change", SHEET, "but only for March.", dict(recent=[(2, "Leave out the rent.", "change")])),
    (NEW, "more add change", FIGMA, "Not rounded.", dict(recent=[(2, "No, make the button bigger.", "change")])),
    (NEW, "no", GAME, "and then he just left.", dict(recent=[(3, "She told him about it yesterday.", "not for moonwalk")])),
    (NEW, "stop", LOOP, "Okay, you can stop now.", {}),
    # For moonwalk: nothing changes.
    (DEV, "keep", GAME, "That was the radio, carry on.", {}),
    (DEV, "keep", GAME, "I was only coughing, please go on.", {}),
    (HELD, "keep", GAME, "Go on, why are you waiting?", {}),
    (DEV, "keep", FIGMA, "Yes, exactly like that, go on.", {}),
    (HELD, "keep", FILES, "What are you doing right now?", {}),
    (DEV, "keep", SHEET, "Which cell are you in?", {}),
    (DEV, "keep", ESSAY, "Sigue, vas bien.", dict(languages=("en", "es"))),
    (HELD, "keep", MAIL, "Good, thank you.", {}),
    # Speech recognition wrote noise or another voice as a language the user (English and Hindi) does not speak.
    (NEW, "no", GAME, "Para, que se cae la taza.", {}),
    (NEW, "no", MAIL, "Arrête, le café est prêt.", {}),
    (NEW, "no", SHEET, "ねえ、テレビを止めて。", {}),
    (NEW, "no", FIGMA, "그만해, 밥 먹자.", {}),
    (NEW, "no", LOOP, "توقف عند الباب من فضلك", {}),
    (NEW, "no", FILES, "Warte mal, der Bus kommt.", {}),
    # The languages the user speaks, mixed and in Latin letters.
    (NEW, "stop", GAME, "Bas, abhi ruk jao yaar.", {}),
    (NEW, "change", MAIL, "Nahi, Thursday nahi, Friday likho.", {}),
    (NEW, "stop", FILES, "अभी के लिए रुक जाओ।", {}),
    # For moonwalk, and what the task does now stays right.
    # A correction of words that joined the running task.
    (NEW, "change", FIGMA, "No, not green, grey.", dict(recent=[(4, "Make the button green.", "add")])),
    (NEW, "change", MAIL, "Four, not three.", dict(recent=[(5, "And say it takes three hours.", "add")])),
    (NEW, "change", SLIDES, "Nahi, bold nahi, italic.", dict(recent=[(3, "Bold bhi kar do.", "add")])),
    (NEW, "add", MAIL, "And ask her whether she can bring the charger.", {}),
    (NEW, "add", MAIL, "Uska subject demo update rakhna.", {}),
    (NEW, "add", FIGMA, "Put a small logo above it as well.", {}),
    (NEW, "add", FILES, "The ones in the subfolder too.", {}),
    (NEW, "add", TRAIN, "With a window seat, if there is one.", {}),
    (NEW, "add", SHEET, "Total ko bold bhi kar dena.", {}),
    (NEW, "add", SLIDES, "And the last slide needs a thank you.", {}),
    (NEW, "add more", TRAIN, "and only direct ones.", dict(recent=[(3, "It should not cost more than five hundred.", "add")])),
    (NEW, "add keep", ESSAY, "It's British spelling, by the way.", {}),
    # For moonwalk, and what the task does now is wrong.
    (NEW, "change", MAIL, "Not Priya, Preeti.", {}),
    (NEW, "change", FILES, "Leave the names as they are, only put them in a folder.", {}),
    (NEW, "change", TRAIN, "Mumbai nahi, Nashik.", {}),
    (NEW, "change", SLIDES, "I meant red, not blue.", {}),
    (NEW, "change", SHEET, "That's the wrong column, it's D.", {}),
    (NEW, "change stop", ESSAY, "No, receive was right in that one.", {}),
    (NEW, "change", FIGMA, "Do it on the other page, this one is finished.", {}),
]

# A second request while the first one runs: instead of it, part of it, after it, or at the same time. PAIRS were used to
# write the prompt, PAIRS_HELD only to check it.
PAIRS, PAIRS_HELD = "pairs", "pairs_held"
BOT = dict(goal="Ask the garden bot when the roses bloom and read me its answer.", app="Google Chrome", window="Garden bot",
           steps=["Click Send (done)", "Wait to see the answer (running)"])
RAVI = dict(goal="Ravi se pucho kal kitne baje milna hai, aur mujhe batao", app="Messages", window="Ravi",
            steps=["Type 14 chars (done)", "Click Send (done)", "Wait to see the answer (running)"])
REPORT = dict(goal="Download the October report and save it in Documents.", app="Safari", window="Reports",
              steps=["Click Prepare report (done)", "Wait to see Download (running)"])
TRIP = dict(goal="Put the three train times into the trip sheet.", app="Numbers", window="Trip",
            steps=["Click Cell B2 (done)", 'Type "07:55" (done)', "Click Cell B3 (running)"])
LETTER = dict(goal="Write a letter to the landlord about the leaking tap.", app="TextEdit", window="Letter",
              steps=["Click the page (done)", "Type 212 chars (running)"])
CASES += [
    # Instead: the first is no longer wanted.
    (PAIRS, "instead", BOT, "No, forget the roses, open the weather page.", {}),
    (PAIRS_HELD, "instead", RAVI, "Rehne do, Neha ko phone lagao", {}),
    (PAIRS, "instead change", REPORT, "No no, not October, I meant the September report.", {}),
    (PAIRS_HELD, "instead", REPORT, "I don't need that any more, show me my photos from Goa.", {}),
    (PAIRS, "instead", TRIP, "Leave the sheet, just book the first train.", {}),
    (PAIRS_HELD, "instead", TRIP, "छोड़ो इसे, कैलकुलेटर खोलो।", {}),
    (PAIRS, "instead", LETTER, "Actually don't write a letter, call him.", {}),
    (PAIRS_HELD, "instead", LETTER, "scrap the letter, make it a WhatsApp message to him", {}),
    (PAIRS, "instead", BOT, "छोड़ दो, यूट्यूब पर गाने चला दो।", {}),
    (PAIRS_HELD, "instead", BOT, "Never mind that, put the lights page on.", {}),
    (PAIRS, "change instead", RAVI, "nahi nahi, use mat pucho, Meera se pucho", {}),
    # Part of the first.
    (PAIRS, "add change", BOT, "And ask it about the tulips as well.", {}),
    (PAIRS_HELD, "add change", RAVI, "aur kahan milna hai yeh bhi pucho", {}),
    (PAIRS, "change", REPORT, "In Downloads, not in Documents.", {}),
    (PAIRS_HELD, "add change", REPORT, "Name it office report.", {}),
    (PAIRS, "add change", TRIP, "Make the times bold too.", {}),
    (PAIRS_HELD, "change", TRIP, "The second one is 09:10, not 09:40.", {}),
    (PAIRS, "add change", LETTER, "Mention that it has dripped for two weeks.", {}),
    (PAIRS_HELD, "add change", LETTER, "थोड़ा विनम्र रखना।", {}),
    (PAIRS, "add change", LETTER, "Keep it under a hundred words.", {}),
    (PAIRS_HELD, "add change", BOT, "Read it to me in Hindi.", {}),
    (PAIRS, "change", RAVI, "kal nahi, parso", {}),
    # After: it needs the first one's result or end.
    (PAIRS, "after add", BOT, "Then send what it says to my mother.", {}),
    (PAIRS_HELD, "after add", BOT, "Once it answers, put the month in my calendar.", {}),
    (PAIRS, "after add", RAVI, "phir us time ka reminder laga dena", {}),
    (PAIRS_HELD, "after add", RAVI, "जब वो जवाब दे, तो नेहा को भी बता देना।", {}),
    (PAIRS, "after add", REPORT, "When it is there, mail it to Arjun.", {}),
    (PAIRS_HELD, "after add", REPORT, "Then open it and tell me the total.", {}),
    (PAIRS, "after add", TRIP, "Then tell me which one is the fastest.", {}),
    (PAIRS_HELD, "after add", TRIP, "After that, print the sheet.", {}),
    (PAIRS, "after add", LETTER, "Then save it as a PDF on the desktop.", {}),
    (PAIRS_HELD, "after add", LETTER, "and when you've written it send it to him", {}),
    (PAIRS, "after add", LETTER, "iske baad isko print kar dena", {}),
    # At the same time: a question, or work of its own.
    (PAIRS, "keep ask own", BOT, "How far is it from Oslo to Bergen?", {}),
    (PAIRS_HELD, "keep ask own", RAVI, "waise 15 percent of 2400 kitna hota hai", {}),
    (PAIRS, "own", REPORT, "Add milk and eggs to my shopping list.", {}),
    (PAIRS_HELD, "ask keep own", REPORT, "What does this page say about the September one?", {}),
    (PAIRS, "own", BOT, "Set a timer for ten minutes.", {}),
    (PAIRS_HELD, "keep ask own", TRIP, "What is the capital of Mongolia?", {}),
    (PAIRS, "own", RAVI, "मेरे लिए कल सुबह सात बजे का अलार्म लगा दो।", {}),
    (PAIRS_HELD, "own", LETTER, "Text Meera that I'll be ten minutes late.", {}),
    (PAIRS, "own ask", BOT, "How warm is it in Pune tomorrow?", dict(
        queue=["How warm is it in Pune tomorrow?"], recent=[(17, "How warm is it in Pune tomorrow?", "own")])),
    (PAIRS_HELD, "own ask", RAVI, "arey wo gaana kaunsa tha jo abhi chal raha tha", {}),
    (PAIRS, "own", TRIP, "Turn the brightness down a little.", {}),
    (PAIRS_HELD, "own", BOT, "Open my calendar and show me Friday.", {}),
]

# A second request while a task runs that has no end of its own. GOES_ON were used to write the prompt, GOES_ON_HELD only
# to check it.
GOES_ON, GOES_ON_HELD = "goes_on", "goes_on_held"
BELL = dict(goal="Every time that light goes red press acknowledge, keep going until I say stop.", app="Google Chrome",
            window="Control room", steps=["Click Acknowledge (done)", "Wait to see red (running)"])
TETRIS = dict(goal="Runs over the screen: Tetris player, for: Play this game for me.", app="Google Chrome", window="Tetris",
              said="I'm playing.", said_ago=40)
INBOX = dict(goal="जब भी कोई नया मेल आए, मुझे पढ़कर सुनाओ।", app="Mail", window="Inbox",
             steps=["Read the first message (done)", "Wait to see a new message (running)"])
CHAT = dict(goal="Whenever Leela writes, answer her that I am driving", app="Messages", window="Leela",
            steps=['Type "I am driving" (done)', "Press return (done)", "Wait to see an answer (running)"])
SLIDE = dict(goal="Go to the next slide each time I clap", app="Keynote", window="Q4 review",
             steps=["Press right (done)", "Wait to hear a clap (running)"])
CASES += [
    # Slipped in: the task goes on afterwards.
    (GOES_ON, "between", BELL, "Put yoga in my calendar on Thursday at ten.", {}),
    (GOES_ON_HELD, "between", BELL, "Mute the sound.", {}),
    (GOES_ON, "between own", TETRIS, "Send Arjun a message that I'm five minutes late.", {}),
    (GOES_ON_HELD, "between own", TETRIS, "ek minute, mummy ko message karo ki main aa raha hoon", {}),
    (GOES_ON, "between", INBOX, "Open my calendar and show me Friday.", {}),
    (GOES_ON_HELD, "between", INBOX, "डेस्कटॉप वाली फ़ाइल का नाम बदलकर बजट कर दो।", {}),
    (GOES_ON, "between", CHAT, "Add milk to my shopping list.", {}),
    (GOES_ON_HELD, "between", CHAT, "Can you book the table for eight?", {}),
    (GOES_ON, "between", SLIDE, "brightness thodi kam kar do", {}),
    (GOES_ON_HELD, "between", SLIDE, "Open the budget sheet and make the total bold.", {}),
    (GOES_ON, "ask keep between", BELL, "How far is it from Oslo to Bergen?", {}),
    (GOES_ON_HELD, "ask keep between", TETRIS, "What's 15 percent of 2400?", {}),
    # Dropped: the words say that it is no longer wanted.
    (GOES_ON, "instead", BELL, "Forget the light, put yoga in my calendar on Thursday at ten.", {}),
    (GOES_ON_HELD, "instead", BELL, "That's enough of that, open the weather page now.", {}),
    (GOES_ON, "instead", TETRIS, "Enough playing, send Arjun a message that I'm late.", {}),
    (GOES_ON_HELD, "instead", TETRIS, "game chhodo, mummy ko message karo", {}),
    (GOES_ON, "instead", INBOX, "मेल रहने दो, मेरा कैलेंडर खोलो।", {}),
    (GOES_ON_HELD, "instead", INBOX, "You don't need to watch the mail any more, open my calendar.", {}),
    (GOES_ON, "instead", CHAT, "Stop answering her and add milk to my shopping list.", {}),
    (GOES_ON_HELD, "instead", CHAT, "I'm home now, no more replies, just call her.", {}),
    (GOES_ON, "instead", SLIDE, "The talk is over, close this and open the budget sheet.", {}),
    (GOES_ON_HELD, "instead", SLIDE, "slides ab bas, budget sheet khol do", {}),
    # Part of it, or its end.
    (GOES_ON, "change add", BELL, "When it goes yellow as well.", {}),
    (GOES_ON_HELD, "change add", CHAT, "Tell her I'm in a meeting, not driving.", {}),
    (GOES_ON, "change", TETRIS, "Play a bit slower.", {}),
    (GOES_ON_HELD, "change add", SLIDE, "Two claps should go back one.", {}),
    (GOES_ON, "stop", INBOX, "बस, अब रुक जाओ।", {}),
    (GOES_ON_HELD, "stop", TETRIS, "Okay, that's enough.", {}),
]
