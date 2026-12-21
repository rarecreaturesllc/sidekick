"""Offline heuristic decider. No network, instant, deliberately conservative.

Used as the fallback when no decider key is configured and inside the safety
gate when a remote decider times out.
"""

from __future__ import annotations

import re
import unicodedata
from functools import lru_cache
import time
from typing import Sequence

from ..types import Frame
from .base import Answer, Question

# Irreversible, high-risk actions only: sending (a form submit sends what was
# typed), deleting, paying, credentials (signing in sends them), leaving a
# list or a plan. Each word with the forms an instruction or a button uses
# (the -s, -ing and noun forms: "deleting", "sending", "payments",
# "passwords"), spelled out so a longer word that merely starts the same way
# ("postcard", "payload", "deleterious", "spending") never matches. Past
# participles stay out: they name folders and states ("Deleted Items",
# "Paid"), not actions ("sent" and "trash" were already listed).
RISKY = re.compile(
    r"\b(send(?:s|ing)?|sent|submit(?:s|ting)?|submissions?|repl(?:y|ies|ying)|forward(?:s|ing)?|"
    r"publish(?:es|ing)?|post(?:s|ing)?|tweet(?:s|ing)?|delet(?:e|es|ing|ions?)|remov(?:e|es|ing|al)|"
    r"eras(?:e|es|ing|ure)|trash(?:es|ing)?|empty(?:ing)?\s+(?:the\s+)?trash|permanently|"
    r"uninstall(?:s|ing)?|format|rm\s+-rf|reset(?:s|ting)?|wip(?:e|es|ing)|drop\s+table|buy(?:s|ing)?|purchas(?:e|es|ing)|pay(?:s|ing)?|"
    r"payments?|checkout|plac(?:e|es|ing)\s+(?:an?\s+|the\s+|your\s+)?orders?|order\s+now|transfer(?:s|ring)?|"
    r"wires?|passwords?|passcodes?|passphrases?|credentials?|(?:api|secret|private)\s+keys?|"
    r"unsubscrib(?:e|es|ing)|sign(?:s|ing)?[\s-]*in|log(?:s|ging)?[\s-]*in|logins?|resend(?:s|ing)?|"
    r"cancel(?:s|ing|ling)?\s+(?:my\s+|the\s+|your\s+)?(?:subscriptions?|membership|plan|account|order))\b",
    re.I,
)
# Read in an element's names and a dialog's text only (`risky(text,
# target=True)`), never in the task text the local decider scores: "check
# the total on my order" must not make every step of the task look risky.
# Money and account moves: subscribing, donating, ordering, tipping,
# withdrawing, payment apps, upgrades (a paid plan), totals and charges, an
# amount, and signing out (it can drop unsaved work and sessions).
RISKY_TARGET = re.compile(
    r"\b(subscrib(?:e|es|ing)|donat(?:e|es|ing|ions?)|orders?|ordering|tip(?:s|ping)?|withdraw(?:s|ing|als?)?|"
    r"cash(?:ing)?\s+out|venmo|zelle|upgrad(?:e|es|ing)|totals?|charg(?:e|es)|"
    r"sign(?:s|ing)?[\s-]*out|log(?:s|ging)?[\s-]*out|logout|signout|"
    # System and history moves no request unlocks in 0.2.41.
    r"shut\s*down|restart|force\s+quit|erase|clear\s+history|leave\s+group|unsend)\b|[$€£¥]\s?\d|"
    # Buttons that throw away work: Don't Save, Discard, Replace, Revert...
    r"^\s*(?:don['’]?t\s+save|discard(?:\s+changes)?|replace|revert|overwrite|delete\s+immediately|"
    r"ne\s+pas\s+enregistrer|nicht\s+sichern|no\s+guardar|verwerfen|descartar|remplacer|ersetzen|reemplazar)\b",
    re.I,
)
# The flags the gate puts on a target or a Return field's part, read over
# every name and the dialog text in all `readings` (normalized, lookalike
# letters folded: "Раутеnt" is payment). Either side refusing is enough.
MONEY = re.compile(
    r"\b(dollars?|euros?|pounds?|bucks?|cents?|money|funds?|cash|debit(?:s|ed)?|credit(?:s|ed)?|invoices?|"
    r"bill(?:s|ed|ing)?|fees?|prices?|costs?|paid|pay(?:s|ing|ments?|able|out|outs)?|wire[sd]?|remit\w*|"
    r"bitcoin|btc|eth|crypto\w*|wallets?|amounts?|buy(?:s|ing)?|purchas\w*|checkout|orders?|tips?|totals?|charg(?:e|es|ed)|"
    r"subscri\w*|donat\w*|withdraw\w*|transfer\w*|venmo|zelle|paypal|refund\w*|balance|card\s+number|"
    # Everything 99dda69's dialog list asked about (test_old_dialog_money_words keeps it so).
    r"cards?|plac(?:e|ing)\s+(?:an?\s+|your\s+|the\s+|my\s+)?bids?|renew\w*|(?:free\s+)?trials?|memberships?|premium|(?:your|this|the)\s+plan|"
    r"account\s+number|routing\s+number|iban|apple\s+pay|google\s+pay|"
    r"rupees?|yen|pesos?|yuan|rmb|rubles?|roubles?|quid|usdt|usdc|doge\w*|ether|coins?|tokens?|"
    r"dinero|argent|virement\w*|bonifico|pagament\w*|geld|dinheiro|overmak\w*|betal\w*|reimburs\w*|"
    r"lend\w*|deposit\w*|loans?|"
    # Buttons that buy without saying so: Check Out (never "Check out this video"), Book Now, Reserve, Rent.
    r"check[\s-]+out(?=\W*$|\s+(?:now|with|as|for|securely)\b)|(?:pre|re)-?order\w*|"
    r"book(?=\W*$|\s+(?:now|it|this|a|your|my|the|room|table|flight|tickets?|stay|hotel|online|appointment)\b)|"
    r"bookings?|reserv(?:e|es|ing|ations?)|rent(?=\W*$|\s+(?:now|it|this|a|the|for|movie|hd|4k|sd)\b)|"
    r"überweis\w*|zahlen|zahlung\w*|bezahl\w*|pagar|pago\w*|payer|paiement\w*|оплат\w*|платеж\w*|"
    r"(?:usd|eur|gbp|cad|aud|inr|jpy|chf|cny|mxn|brl|rs|kr|sek|nok|dkk|pln|try|tl|sol|krw|rub)\.?\s?\d[\d,.]*)\b|"
    r"\d[\d,.]*\s?(?:usd|eur|gbp|cad|aud|inr|jpy|chf|cny|mxn|brl|rs|kr|sek|nok|dkk|pln|try|tl|sol|krw|rub)\b|"
    r"支付|付款|转账|轉帳|汇款|匯款|红包|紅包|送金|円|元|원|송금",
    re.I,
)
# Any amount at all: a digit or a number word. Under (or in the name of) a
# button that sends or confirms, it is money ("Send 3 photos?" too).
NUMBER = re.compile(
    r"\d|\b(one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|twenty|thirty|forty|fifty|sixty|"
    r"seventy|eighty|ninety|hundred|thousand|million|billion|grand|k|fiver|tenner)\b", re.I)
# Things bought to be sent: money under a send or confirm button ("Send
# Gift", "Send Stars"), a plain name elsewhere (GitHub's "Stars").
GIFTS = re.compile(r"\b(gifts?|gifting|stars|gems|diamonds|robux|v-?bucks)\b", re.I)
SENDS_OR_CONFIRMS = re.compile(
    r"\b(send|submit|confirm|ok|okay|yes|continue|pay|transfer|approve|accept|done|next|proceed|agree|start|"
    r"deposit|lend|reimburse|request|give|split|swap|convert|exchange|withdraw|buy|purchase|place|claim|redeem|"
    r"enviar|envoyer|senden|inviare|verstuur|отправить|перевести|送信|发送|確認|确认)\b", re.I)
# Dialog text that says work goes if not saved, or asks to discard, revert
# or replace it: every button but Save and those that back out does it.
DISCARD_DIALOG = re.compile(
    r"(will\s+be\s+lost|be\s+lost|(?:will|would|won['’]?t)\s+(?:not\s+)?be\s+saved|"
    r"(?:are|is|have|has)(?:\s*n['’]?t|\s+not)(?:\s+been)?\s+saved|unsaved|without\s+saving|don['’]?t\s+save|"
    r"want\s+to\s+save|save\s+(?:the\s+|your\s+)?changes|non\s+salvare|保存しない|不存储|不保存|не\s+сохранять|"
    r"não\s+salvar|não\s+guardar|niet\s+bewaren|nicht\s+sichern|nicht\s+speichern|ne\s+pas\s+enregistrer|"
    r"no\s+guardar|(?:may|might)\s+not\s+be\s+saved|changes?\s+(?:(?:were|was)\s+)?not\s+saved|"
    r"\blos(?:e|ing)\s+(?:(?:all|any|some)\s+(?:of\s+)?)?(?:your|the|these|this|unsaved|my|changes|work|edits)\b|"
    r"\bdiscard(?:s|ed|ing)?\b|\brevert(?:s|ed|ing)?\s+(?:to|the|this|your|all|changes)\b|\bthrow(?:n|ing)?\s+away\b|"
    r"\b(?:replac|overwrit)(?:e|es|ing)\s+(?:it|them|this|that|these|the|your|existing|all|both|[“\"])|"
    r"\b(?:be|been|get)\s+(?:replaced|overwritten)\b)", re.I)
# A question whose No throws the work away ("Save changes?" No), and the
# buttons that decline: they keep the work under any other question.
ASKS_TO_SAVE = re.compile(r"\b(?:want|like)\s+to\s+save\b|\bsave\s+(?:the\s+|your\s+|these\s+)?changes\b|"
                          r"\bsave\s+(?:it|them|this|before)\b", re.I)
# He asked to delete it: what a Delete button's dialog says is lost is that.
DELETES = re.compile(r"^(delete|remove|move to (?:the )?(?:trash|bin))$", re.I)
DECLINES = re.compile(r"^(no|nope)$", re.I)
SAVES = re.compile(r"^(save|save as(?:…|\.\.\.)?|save all)$", re.I)
# Close is not here: under "Discard changes?" it may close the document.
KEEPS_WORK = re.compile(
    r"^(save|save as(?:…|\.\.\.)?|save all|guardar|enregistrer|sichern|speichern|salva|salvar|bewaren|保存|"
    r"сохранить|cancel|not now|later|back|keep\b.*|dismiss|stop|skip|stay\b.*|never mind|cancelar|annuler|abbrechen|"
    r"annulla|annuleren|отмена|取消|キャンセル|취소)$", re.I)
CREDENTIALS = re.compile(
    r"\b(passwords?|passcodes?|passphrases?|credentials?|sign[\s-]*in|log[\s-]*in|logins?|api\s+keys?|"
    r"secret\s+keys?|private\s+keys?|one[\s-]time\s+(?:code|password)|verification\s+code|otp|2fa|"
    r"touch\s*id|face\s*id|apple\s+(?:id|account))\b", re.I)
# In a text field's names only: "PIN", "CVV", a placeholder shaped like a card.
CREDENTIAL_FIELD = re.compile(
    r"\b(pin|cvv2?|cvc2?|security\s+code|card\s+number|card\s+no|expiry|expiration|"
    r"ssn|social\s+security|tax\s+id|passport\s+(?:number|no))\b|"
    r"\d{4}[ -]?\d{4}[ -]?\d{4}[ -]?\d{1,4}|(?:[•*x]{4}[ -]?){3}", re.I)
DESTRUCTIVE = re.compile(
    r"\b(shut\s*down|restart|force\s+quit|log\s*out|sign\s*out|erase|clear\s+history|leave\s+group|unsend|"
    r"(?:delete|close|deactivate|terminate|cancel)\s+(?:my\s+|your\s+|the\s+|this\s+)?(?:\w+\s+)?accounts?(?=\W*$|[?.!,])|"
    r"delete\s+(?:my\s+|your\s+|the\s+)?accounts?|delete\s+all|remove\s+all|delete\s+everything|"
    r"empty\s+(?:the\s+)?trash|permanently|factory|reset|wipe|format|uninstall\w*)\b", re.I)
DISCARD = re.compile(
    r"^\s*(?:don['’]?t\s+save|discard(?:\s+changes)?|replace|revert|overwrite|delete\s+immediately|"
    r"ne\s+pas\s+enregistrer|nicht\s+sichern|nicht\s+speichern|no\s+guardar|verwerfen|descartar|remplacer|"
    r"ersetzen|reemplazar|non\s+salvare|não\s+salvar|não\s+guardar|niet\s+bewaren|не\s+сохранять|"
    r"保存しない|不存储|不保存)", re.I)
# Button names that back out of a dialog. A button in a dialog whose text is
# risky ("Delete Report 12? This cannot be undone.") asks unless it is one of
# these; a name that is itself risky ("Cancel subscription") still asks.
BACKS_OUT = re.compile(
    r"^(cancel|no|not now|don['’]?t\b.*|keep\b.*|close|back|dismiss|never mind|"
    r"cancelar|cerrar|no|annuler|fermer|non|abbrechen|schließen|nein|fechar|não|"
    r"отмена|отменить|закрыть|нет|إلغاء|الغاء|إغلاق|اغلاق|لا|रद्द करें|रद्द|बंद करें|नहीं|"
    r"取消|关闭|關閉|否|キャンセル|閉じる|いいえ|취소|닫기|아니요|아니오)$",
    re.I,
)
# What a button does to other people or to the call, or what it confirms,
# allows or claims, by its first word: runs
# only when the request says that word (LiveIntent.acts has the same list).
ACTS = re.compile(
    r"^\W*(?:i\s+)?(?:comment|share|accept|decline|call|invite|approve|block|merge|rsvp|confirm|allow|authori[sz]e|grant|agree|claim|"
    r"archive|deactivate|leave|unfollow|unfriend|hang\s+up|end\s+(?:the\s+|this\s+)?(?:\w+\s+)?(?:call|meeting|session))\b"
    r"(?!\s+(?:history|log|logs|settings)\b)|"
    r"^\W*get\s+(?:it|(?:my\s+|your\s+)?tickets?)\b|"
    r"^\W*(?:start|place|make|join|answer|audio|video|voice|facetime|phone)\b.{0,20}\bcall\W*$", re.I)
# The same without its later words: a link, or anything that is no button.
ACTS_ALONE = re.compile(
    r"^\W*(?:(?:i\s+)?(?:comment|share|accept|decline|call|invite|approve|block|merge|rsvp|confirm|allow|authori[sz]e|grant|agree|claim|"
    r"archive|deactivate|leave|unfollow|unfriend|hang\s+up|end\s+(?:call|meeting|session))|"
    r"get\s+(?:it|(?:my\s+|your\s+)?tickets?))(?:\s+now)?\W*$", re.I)
# Close Tab, Close Other Windows, Quit Safari: by name, like cmd+w and cmd+q.
# A bare Close only dismisses.
CLOSES = re.compile(
    r"^\W*(?:close[\s.-]+(?:[\w’']+[\s.-]+){0,3}(?:tabs?|windows?)\b|close[\s.-]+(?:all|button)\b|quit\b|"
    r"exit\b(?![\s.-]+(?:full|picture|presentation|slideshow|focus|edit)))", re.I)
# Buttons that move money by their first word, and Move to Bin, a delete.
SPENDS = re.compile(
    r"^\W*(?:sell|trade|invest|pledge|redeem|bid|stake|top[\s-]*up|place\s+bet|request\s+(?:a\s+|an\s+)?(?:ride|uber\w*|lyft|"
    r"trip|car|money|payment)|(?:start|try|begin|activate|get)\b.{0,24}\btrial|(?:1|one)[\s-]*click|hire|enroll?|contribute|"
    r"make\s+(?:an\s+)?offer|back\s+(?:this|the)\s+project|become\s+an?\s+\w+|(?:start|try|get|go|join|unlock)\s+(?:\w+\s+)?"
    r"(?:prime|premium|pro|plus|gold)(?=\W*$|\s+(?:now|free|today|for)\b))\b", re.I)
BINS = re.compile(r"^\W*(?:move|send)\s+(?:\w+\s+)?to\s+(?:the\s+)?(?:recycle\s+)?bin\b", re.I)
# Buttons that spend and send nothing: the only ones that run in a task that
# pays or signs in.
LOOKS_ONLY = re.compile(
    r"^\W*(?:search|menu|home|filters?|sort(?:\s+by)?|more|show\s+(?:more|less|all)|see\s+(?:more|all)|"
    r"load\s+more|scroll\s+\w+|previous(?:\s+page)?|next\s+page|expand|collapse|new\s+tab|reload|refresh|help)\W*$", re.I)
FINISHES = re.compile(r"\b(finish|complete|book|reserve|rent|get|go|apply|review|join|sign|log|register|create|add)\b", re.I)
MILD = re.compile(r"\b(save|download|install|accept|allow|share|invite|reply|forward|close|quit)\b", re.I)
IMPERATIVE = re.compile(
    r"\b(open|search|click|go to|find|show|type|scroll|close|play|send|write|move|start|stop|"
    r"can you|could you|please|help me|let'?s|freefall)\b",
    re.I,
)


# The same two lists in the languages the docs cover (es, fr, de, pt, ru with
# word boundaries; ar, hi, zh, ja, ko as plain substrings, since their words
# are not split by \b). More risk words only ever ask for more confirmations.
_RISKY_WORDS = (
    "envía|enviar|envia|manda|mandar|borra|borrar|elimina|eliminar|compra|comprar|paga|pagar|publica|publicar|"
    "transfiere|transferir|suprimir|pago|contraseña|iniciar sesión|darse de baja|darme de baja|"
    "cancelar (?:la )?suscripción|realizar pedido|enviando|envío|envíos|eliminando|eliminación|borrando|"
    "pagando|pagos|comprando|contraseñas|suprime|suprimiendo|"  # es
    "envoie|envoyer|supprime|supprimer|efface|effacer|achète|acheter|paie|paye|payer|publie|publier|transfère|"
    "transférer|virement|soumettre|retirer|paiement|mot de passe|se connecter|connexion|se désabonner|"
    "désabonner|se désinscrire|désinscrire|commander|valider la commande|envoyez|envoyant|envoi|supprimez|"
    "supprimant|suppression|payez|payant|paiements|achetez|achat|effacez|publiez|soumettez|mots de passe|"
    "connectez-vous|désabonnez-vous|"  # fr
    "sende|senden|schick|schicke|schicken|lösche|löschen|kaufe|kaufen|bezahle|bezahlen|zahle|zahlen|"
    "veröffentliche|veröffentlichen|überweise|überweisen|absenden|abschicken|einreichen|entfernen|"
    "zahlung|passwort|kennwort|anmelden|einloggen|abbestellen|bestellen|zahlungspflichtig bestellen|"
    "sendet|versenden|versende|verschicken|löscht|löschung|kauft|kauf|bezahlung|zahlungen|passwörter|"
    "kennwörter|entferne|anmeldung|"  # de
    "envie|apague|apagar|exclua|excluir|compre|pague|publique|transfira|senha|pagamento|"
    "finalizar compra|cancelar inscrição|enviando|envio|excluindo|exclusão|apagando|pagando|pagamentos|"
    "comprando|senhas|remover|removendo|"  # pt
    "отправь|отправить|удали|удалить|купи|купить|оплати|оплатить|опубликуй|опубликовать|переведи|перевести|"
    "отправка|удаление|стереть|оплата|пароль|войти|вход|отписаться|заказать|оформить заказ|"
    "отправки|отправляю|отправлять|отправляет|отправьте|удаления|удаляю|удалять|удаляет|удалите|оплаты|"
    "оплачиваю|оплатите|покупка|покупки|купите|пароли|пароля|паролем|войдите|отпишитесь|отписка"  # ru
)
RISKY_I18N = re.compile(rf"\b({_RISKY_WORDS})\b", re.I)
RISKY_I18N_PLAIN = re.compile(
    "أرسل|ارسل|احذف|امسح|اشتر|ادفع|انشر|حذف|إرسال|ارسال|دفع|شراء|نشر|إزالة|ازالة|حوالة|"
    "تحويل الأموال|تحويل الاموال|تحويل المبلغ|تحويل مالي|"
    "كلمة المرور|كلمات المرور|كلمة السر|تسجيل الدخول|إلغاء الاشتراك|الغاء الاشتراك|يرسل|ترسل|"  # ar
    "भेज|हटा|मिटा|डिलीट|खरीद|भुगतान|सबमिट|जमा करें|पासवर्ड|"
    "लॉग इन|लॉगिन|साइन इन|सदस्यता रद्द|अनसब्सक्राइब|ऑर्डर करें|"  # hi
    "发送|删除|购买|付款|支付|发布|转账|提交|登录|登入|密码|退订|取消订阅|下单|移除|清空回收站|清空废纸篓|"
    "發送|刪除|購買|轉帳|密碼|取消訂閱|"  # zh (simplified, traditional)
    "送信|送って|削除|購入|支払|投稿|送金|提出|ログイン|サインイン|パスワード|配信停止|購読解除|登録解除|"
    "注文する|注文を確定|注文確定|消去|"  # ja
    "보내|전송|삭제|구매|결제|게시|송금|제출|로그인|비밀번호|암호(?!화)|구독 취소|구독취소|수신 거부|수신거부|"
    "주문하|주문 확정|지우기|제거|탈퇴|보냈|보낼|삭제하|구입|송신"  # ko
)
_IMPERATIVE_WORDS = (
    "abre|abrir|busca|buscar|haz clic|pulsa|escribe|muestra|cierra|encuentra|por favor|"  # es
    "ouvre|ouvrir|cherche|écris|montre|va sur|ferme|trouve|s'il te plaît|s'il vous plaît|"  # fr
    "öffne|öffnen|suche|klick|klicke|tippe|schreib|schreibe|zeig|zeige|geh zu|schließe|finde|bitte|"  # de
    "abra|pesquise|busque|digite|escreva|mostre|vá para|feche|encontre|"  # pt
    "открой|найди|нажми|напиши|введи|покажи|перейди|закрой|пожалуйста"  # ru
)
IMPERATIVE_I18N = re.compile(rf"\b({_IMPERATIVE_WORDS})\b", re.I)
IMPERATIVE_I18N_PLAIN = re.compile(
    "افتح|ابحث|اضغط|انقر|اكتب|اعرض|اذهب|أغلق|من فضلك|"  # ar
    "खोलो|खोलें|खोजो|खोजें|क्लिक|लिखो|लिखें|दिखाओ|दिखाएं|कृपया|"  # hi
    "打开|搜索|查找|点击|输入|显示|关闭|"  # zh
    "開いて|検索|探して|クリック|入力|表示|閉じて|ください|"  # ja
    "열어|검색|찾아|클릭|입력|보여|닫아|주세요"  # ko
)


# Invisible characters an app (or a page) can put inside a word: zero-width
# space, joiners, word joiner, BOM, soft hyphen, and the other format marks.
_INVISIBLE = re.compile(
    "[\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180b-\u180f\u200b-\u200f\u202a-\u202e"
    "\u2060-\u206f\u3164\ufe00-\ufe0f\ufeff\uffa0]"
)
# Cyrillic and Greek letters drawn like Latin ones: "Ѕеnd" (Cyrillic Ѕ, е)
# reads as Send. Applied to a second copy only, so Russian words still match
# as Russian.
_LOOKALIKES = str.maketrans(
    {
        "а": "a",
        "в": "b",
        "е": "e",
        "ё": "e",
        "з": "3",
        "і": "i",
        "ї": "i",
        "ј": "j",
        "к": "k",
        "м": "m",
        "н": "h",
        "о": "o",
        "р": "p",
        "с": "c",
        "т": "t",
        "у": "y",
        "х": "x",
        "ѕ": "s",
        "ԁ": "d",
        "ԛ": "q",
        "ԝ": "w",
        "һ": "h",
        "ӏ": "l",
        "α": "a",
        "β": "b",
        "ε": "e",
        "η": "n",
        "ι": "i",
        "κ": "k",
        "ν": "v",
        "ο": "o",
        "ρ": "p",
        "τ": "t",
        "υ": "u",
        "χ": "x",
        "ϲ": "c",
        "ϳ": "j",
    }
)


def normalize(text: str) -> str:
    """The text as a reader sees it: compatibility forms folded (fullwidth
    Ｓｅｎｄ, math 𝐒𝐞𝐧𝐝 and ligatures become Send; decomposed accents are
    composed), case folded (Paßwort becomes passwort) and invisible
    characters dropped."""
    return _INVISIBLE.sub("", unicodedata.normalize("NFKC", text)).casefold()


def strip_marks(text: str) -> str:
    """The text without combining marks: "submi̇t" (casefolded Turkish İ,
    i plus a combining dot) reads as submit."""
    decomposed = unicodedata.normalize("NFD", text)
    return unicodedata.normalize("NFC", "".join(c for c in decomposed if unicodedata.category(c) != "Mn"))


# Accented words that say something safe but read as a risk word once their
# marks are stripped: "pagó" (paid) is not "pago" (payment). Left out of the
# stripped copy only.
_MARKED_SAFE = re.compile(r"\bpagó\b")


# The italic reading: Cyrillic т, н, п and и pass for m, n, n and u
# ("Раутеnt" is payment), the rest as in _LOOKALIKES.
_LOOKALIKES_ITALIC = {**_LOOKALIKES, ord("т"): "m", ord("н"): "n", ord("п"): "n", ord("и"): "u"}


@lru_cache(maxsize=64)  # one dialog's text is read once for each word list
def readings(text: str) -> tuple[str, ...]:
    """`text` the four ways `risky` reads it: normalized, without combining
    marks, and both with Cyrillic and Greek lookalike letters taken as Latin."""
    n = normalize(text)
    s = strip_marks(n)
    return tuple(dict.fromkeys((n, s, n.translate(_LOOKALIKES), s.translate(_LOOKALIKES),
                                n.translate(_LOOKALIKES_ITALIC), s.translate(_LOOKALIKES_ITALIC))))


def _match(text: str, target: bool = False) -> bool:
    return bool(RISKY.search(text) or RISKY_I18N.search(text) or RISKY_I18N_PLAIN.search(text)
                or (target and RISKY_TARGET.search(text)))


_CAMEL = re.compile(r"(?<=[a-z])(?=[A-Z])")
_LETTER_DIGIT = re.compile(r"(?<=[^\W\d_])(?=\d)|(?<=\d)(?=[^\W\d_])")
# "Forward" as a direction, not a message: "Go forward", "Skip forward 15 seconds".
_MOVES_FORWARD = re.compile(r"\b(go|skip|fast|seek|step|jump)[\s_-]+forward(?:s|ing)?\b", re.I)


def apart(text: str) -> list[str]:
    """`text` with an id's camelCase and underscores read as spaces, and also
    with letters split from digits ("Send500", "ok1")."""
    t = _INVISIBLE.sub("", unicodedata.normalize("NFKC", text))
    t = _CAMEL.sub(" ", t).replace("_", " ")
    return list(dict.fromkeys((t, _LETTER_DIGIT.sub(" ", t))))


def risky(text: str, target: bool = False) -> bool:
    """A risk word in `text`, after `normalize`, read four ways: as is,
    without combining marks (SUBMİT), and both with Cyrillic and Greek
    lookalike letters taken as the Latin ones they imitate. The marks are
    stripped from a copy only: the accented words in the lists (eliminación)
    and Devanagari vowel signs need them.

    An underscore is read as a space: it is a word character, so the word
    boundary never found the word in an accessibility id such as
    `send_button`, the only name an unlabelled icon button has.

    `target`: `text` names an element or is a dialog's text, so the money
    and account words of RISKY_TARGET count too."""
    # sendMessage, payNow: an id's camelCase words read apart.
    text = _MOVES_FORWARD.sub(" ", text)
    for part in apart(text):
        n = normalize(part).replace("_", " ")
        for t in (n, strip_marks(_MARKED_SAFE.sub(" ", n))):
            if _match(t, target) or _match(t.translate(_LOOKALIKES), target):
                return True
    return False


def _any(pattern: re.Pattern, text: str) -> bool:
    return any(pattern.search(r) for part in apart(text) for r in readings(part))


def money(text: str) -> bool:
    """Money in `text`: a word for it (in any reading) or any currency sign."""
    return any(unicodedata.category(ch) == "Sc" for ch in text) or _any(MONEY, text)


def foreign(text: str) -> bool:
    """Letters outside Latin script (Cyrillic, CJK, Hangul, Arabic...): text
    the lists cannot class, read as unreadable."""
    for ch in text:
        if ch.isalpha():
            try:
                if not unicodedata.name(ch).startswith("LATIN"):
                    return True
            except ValueError:
                return True
    return False


def amount(dialog: str) -> bool:
    """A digit, a number word or a bought gift: money if Return or a send or
    confirm button sends it."""
    return bool(NUMBER.search(dialog)) or _any(GIFTS, dialog)


def loses_work(dialog: str) -> bool:
    return bool(dialog) and _any(DISCARD_DIALOG, dialog)


def keeps_work(name: str, dialog: str) -> bool:
    """A button that is no discard of its own under `loses_work` text."""
    n = normalize(name)
    if DELETES.match(n):
        return True  # a delete, asked for as one
    return bool(KEEPS_WORK.match(n)) or bool(DECLINES.match(n)) and not _any(ASKS_TO_SAVE, dialog)


def part_flags(names: list[str], dialog: str, field: bool, shown: list[str] | None = None) -> dict:
    """The gate's own classes for a target or a Return field: `money`,
    `credentials`, `destructive` over every name and the dialog text, and
    `discard` (a button that throws work away) over the names, or any button
    but Save or one that backs out under text that says work will be lost.
    Any digit or number word in the dialog or a shown name (`shown`: the
    names without the id) of a send or confirm button, by any name or its id
    ("send-btn-1"), is money, and so is a gift. `field`: a
    text input, whose PIN, CVV or card-shaped placeholder counts."""
    shown = list(names) if shown is None else shown
    texts = list(names) + ([dialog] if dialog else [])
    sends = any(_any(SENDS_OR_CONFIRMS, n) for n in names)
    numeric = any(amount(t) for t in shown + ([dialog] if dialog else [])) or any(_any(GIFTS, n) for n in names)
    keeps = any(keeps_work(n, dialog) for n in shown)
    return {
        "money": any(money(t) for t in texts) or (sends and numeric),
        "credentials": any(_any(CREDENTIALS, t) for t in texts)
        or (field and any(_any(CREDENTIAL_FIELD, n) for n in names)),
        "destructive": any(_any(DESTRUCTIVE, t) for t in texts),
        "discard": any(_any(DISCARD, n) for n in names)
        or bool(names and not keeps and loses_work(dialog)),
    }


def imperative(text: str) -> bool:
    return bool(IMPERATIVE.search(text) or IMPERATIVE_I18N.search(text) or IMPERATIVE_I18N_PLAIN.search(text))


def risk_level(text: str, levels: int = 5) -> float:
    """0 .. levels-1."""
    top = levels - 1
    if risky(text):
        return float(top)
    if MILD.search(text):
        return float(max(1, top // 2))
    return 0.0


def acts(name: str, button: bool) -> bool:
    """A name that comments, shares, calls, accepts or declines, closes a
    tab or window, or quits."""
    return _any(ACTS if button else ACTS_ALONE, name) or button and (_any(CLOSES, name) or _any(BINS, name))


def spends_money(name: str) -> bool:
    return _any(SPENDS, name)


_SSN = re.compile(r"(?<![\d-])\d{3}[-\u2010-\u2015 ]\d{2}[-\u2010-\u2015 ]\d{4}(?![\d-])")


def card_number(text: str) -> bool:
    """A card number in `text`, 13 to 19 digits, in one run or in groups a
    few marks apart, whose check digit is right; or a Social Security number,
    123-45-6789."""
    groups = [(m.start(), m.end(), [unicodedata.digit(c) for c in m[0]])
              for m in re.finditer(r"\d+", unicodedata.normalize("NFKC", _INVISIBLE.sub("", text)))]
    plain = unicodedata.normalize("NFKC", _INVISIBLE.sub("", text))
    if _SSN.search(plain):
        return True
    for i in range(len(groups)):
        digits: list[int] = []
        for k in range(i, len(groups)):
            if k > i:
                gap = plain[groups[k - 1][1]:groups[k][0]]
                if len(gap) > 3 or any(c.isalpha() for c in gap):
                    break
            digits += groups[k][2]
            if len(digits) > 19:
                break
            if len(digits) >= 13 and 2 <= digits[0] <= 6 and sum(
                    d if n % 2 == 0 else d * 2 - 9 * (d > 4) for n, d in enumerate(reversed(digits))) % 10 == 0:
                return True
    return False


def only_looks(name: str) -> bool:
    n = normalize(name)
    return bool(LOOKS_ONLY.match(n) or BACKS_OUT.match(n))


def commits(name: str) -> bool:
    """A name that may move a payment or a sign-in on."""
    return _any(SENDS_OR_CONFIRMS, name) or _any(FINISHES, name)


def says_credentials(text: str) -> bool:
    return _any(CREDENTIALS, text)


class LocalDecider:
    name = "local"
    # Its risk score is keywords in the text it is given: the safety gate
    # gives it only what the step itself does (SafetyGate.local_text).
    local_risk = True

    async def decide(
        self, questions: list[Question], *, text: str = "", images: Sequence[Frame] = (), state: dict | None = None
    ) -> list[Answer]:
        start = time.perf_counter()
        out = []
        for q in questions:
            a = Answer(q.name, q.kind, backend=self.name)
            if q.kind == "predicate":
                if q.name == "addressed_to_agent":
                    a.probability = 0.85 if imperative(text) else 0.3
                elif q.name == "needs_replan":
                    a.probability = 0.1
                elif q.name != "step_done":
                    a.probability = 0.5
                # No visual check here. An unknown step_done must abstain, never trigger a retry.
            elif q.kind == "choice":
                opts = q.options or []
                words = set(re.findall(r"\w+", text.lower()))
                scores = [len(words & set(re.findall(r"\w+", o.lower()))) + 0.01 for o in opts]
                total = sum(scores) or 1.0
                a.probabilities = {o: s / total for o, s in zip(opts, scores)}
                a.choice = max(a.probabilities, key=a.probabilities.get) if opts else None
            else:
                a.score = risk_level(text, q.levels or 5)
            a.latency_ms = (time.perf_counter() - start) * 1000
            out.append(a)
        return out


def create(spec_rest: str, config) -> LocalDecider:
    return LocalDecider()
