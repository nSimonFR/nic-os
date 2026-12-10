"""
One-sentence summary on top of a journal-daily memo, through tiny-llm-gate.

The model sees the memo's visible text and the day's photo collage: links,
collapsed <details> blocks (meeting titles, family history), the past-facing
sections, birthdays, project and work notes are stripped first, since the default
model runs in the cloud. `day_context` adds what the memo alone doesn't say: the
date, the day before's title, which 🏡 is home and which agenda events recur.
"""

import base64
import hashlib
import json
import re
import socket
import urllib.error
import urllib.request
from collections import Counter
from datetime import timedelta

PROMPT = """\
Tu écris le titre d'une entrée de journal personnel (celui de Nicolas, à Paris) : une ligne qui dit ce qui définit CETTE journée, ce qu'il voudra retrouver en la relisant dans un an.

Repères de lieux : « 🏡 Chez moi » est son appartement, « ❤️ Alfie » est chez Alfie, sa compagne ; y être n'est jamais un événement. Les autres 🏡 sont chez des proches. Les lignes « Airbnb · … » sont des voyageurs qui louent son appartement : ne les mentionne jamais.

Ce qui compte, du plus fort au plus faible :
1. L'inhabituel : voyage, vol, nouveau lieu, visite chez des proches, sortie ou événement ponctuel (spectacle, concert, fête, dîner, anniversaire fêté), rendez-vous qui compte (entretien, examen, médecin).
2. Le sport marquant : record sportif 🏆 (pas d'électricité), niveau d'escalade franchi ⬆️, longue sortie.
3. Seulement si rien d'autre : un rendez-vous régulier (marqué « hebdo » dans l'entrée ; ne recopie pas ce mot), un film, une longue session de jeu.

Jamais : la météo (sauf neige, canicule, tempête), la musique, les séries d'affilée 🔥, les pas, les trajets ni les retours à la maison, le travail et ses réunions, l'électricité, les dépenses, la paperasse et les rappels (déclarer, payer, organiser, ménage), les objets visibles sur les photos, les anniversaires et la généalogie hors agenda.
Les photos montrent ce qui s'est passé (fête, repas, sortie, compagnie) : sers-t'en, sans décrire les objets ni deviner qui y figure. Un événement à heure fixe de l'agenda compte, sauf si les photos et les trajets montrent que tu étais ailleurs. Un événement « Journée » est souvent un séjour de plusieurs jours ou un pense-bête sur d'autres personnes : ne le retiens que si les photos ou les trajets t'y placent. Pour dire où s'est passée la journée, fie-toi aux photos et aux trajets, jamais au lieu d'un événement. Un nom devant une adresse (« Eileen, Rue Monge ») désigne un commerce ou un lieu, jamais une personne ni un domicile. N'écris ni « prévu » ni « peut-être ».
Le titre de la veille n'est là que pour varier la tournure : ne le recopie pas, ne compte pas les jours.

Forme : une phrase nominale en français, 14 mots au plus, première personne si un verbe est nécessaire, comme une note de carnet. Commence par ce qui définit la journée ; « puis » seulement entre deux moments de même poids, dans l'ordre de la journée. Rien qui ne soit écrit dans l'entrée ou visible sur les photos (ni ressenti, ni action, ni circonstance), pas de chiffre sauf s'il fait la journée, pas d'emoji, pas de guillemets, aucune formule creuse (tranquille, ordinaire, bien remplie). Si rien ne ressort, trois ou quatre mots : « Dimanche à la maison. », « Travail, puis Stardew Valley. »
"""
SKIP = (
    "### 🕰",
    "### 🌳",
    "### 🎂",
    "### 🛠",
    "### 💻",
)  # the past, birthdays the calendar may not hold, project and work notes


def visible(text):
    """The memo as the model should see it: no links, no collapsed blocks, no
    tags, no past-facing sections."""
    text = re.sub(r"<details>.*?</details>", "", text, flags=re.S)
    text = re.sub(r"\[([^\]]*)\]\([^)]*\)", r"\1", text)
    out, skip = [], False
    for line in text.splitlines():
        if line.startswith("### "):
            skip = line.startswith(SKIP)
        if line.startswith("_____"):
            break
        if not skip and line.strip() and not line.startswith("Voir "):
            out.append(line)
    return "\n".join(out)


WEEKDAYS = ("lundi", "mardi", "mercredi", "jeudi", "vendredi", "samedi", "dimanche")
MONTHS = (
    "janvier",
    "février",
    "mars",
    "avril",
    "mai",
    "juin",
    "juillet",
    "août",
    "septembre",
    "octobre",
    "novembre",
    "décembre",
)
HOME = "🏡 Chez moi"
HOME_RE = re.compile(r"🏡 (.+?)(?= →| ·|$)", re.M)
AGENDA_LINE = re.compile(r"^- \*\*[^*\n]*\*\* (.+)$", re.M)
CONTEXT_WEEKS = 6
WEEKLY_MIN = 3  # days among the last CONTEXT_WEEKS weeks an event must show up on


def agenda_titles(text):
    """The `### 📅 Agenda` section's event titles."""
    m = re.search(r"^### 📅 Agenda\n(.*?)(?=^### |^_____|\Z)", text, re.S | re.M)
    return AGENDA_LINE.findall(m.group(1)) if m else []


def day_context(day, state):
    """What the memo doesn't say, from the previous days' entries in `state`:
    {"date", "prev" (the day before's title), "home" (the 🏡 label seen on most
    days: Dawarich names the flat, not "home"), "weekly" (agenda titles seen on
    WEEKLY_MIN+ days, Airbnb stays aside)}."""
    past = [
        state.get((day - timedelta(days=n)).isoformat()) or {}
        for n in range(1, CONTEXT_WEEKS * 7 + 1)
    ]
    texts = [p.get("text") or "" for p in past]
    homes = Counter(h for t in texts for h in set(HOME_RE.findall(t))).most_common(1)
    seen = Counter(a for t in texts for a in set(agenda_titles(t)))
    return {
        "date": f"{WEEKDAYS[day.weekday()]} {day.day} {MONTHS[day.month - 1]} {day.year}",
        "prev": past[0].get("summary") or "",
        "home": homes[0][0] if homes else "",
        "weekly": sorted(
            a for a, n in seen.items() if n >= WEEKLY_MIN and not a.startswith("Airbnb")
        ),
    }


def prompt_text(text, ctx=None):
    """The user message: the context lines, then the visible memo with home
    relabelled and recurring events marked « (hebdo) »."""
    body = visible(text)
    if not ctx:
        return body
    if ctx.get("home"):
        body = re.sub(
            rf"🏡 {re.escape(ctx['home'])}(?= →| ·|$)", HOME, body, flags=re.M
        )
    weekly = set(ctx.get("weekly") or ())
    body = AGENDA_LINE.sub(
        lambda m: m.group(0) + (" (hebdo)" if m.group(1) in weekly else ""), body
    )
    prev = ctx.get("prev") or "-"
    if ctx.get("home"):  # titles written before the relabel name the flat
        prev = re.sub(rf"\b(chez|à) {re.escape(ctx['home'])}\b", "chez moi", prev)
    head = [f"Date : {ctx['date']}"] if ctx.get("date") else []
    head.append(f"Titre de la veille : {prev}")
    return "\n".join(head) + "\n\n" + body


def source_hash(text, image_key="", ctx=None):
    """Changes with the visible text, its context, the photos or the prompt: any one means a new sentence."""
    return hashlib.sha256(
        (PROMPT + prompt_text(text, ctx) + image_key).encode()
    ).hexdigest()[:16]


def chat(gate, model, system, user, opener=None, timeout=120):
    """The gate's reply to one system+user exchange, or None when the gate or model is unavailable."""
    body = json.dumps(
        {
            "model": model,
            "temperature": 0.2,
            "messages": [
                {"role": "system", "content": system},
                {"role": "user", "content": user},
            ],
        }
    ).encode()
    req = urllib.request.Request(
        f"{gate}/v1/chat/completions",
        data=body,
        method="POST",
        headers={"Authorization": "Bearer ollama", "Content-Type": "application/json"},
    )
    try:
        with (opener or urllib.request.urlopen)(req, timeout=timeout) as r:
            return json.load(r)["choices"][0]["message"]["content"]
    except (
        urllib.error.URLError,
        TimeoutError,
        socket.timeout,
        KeyError,
        IndexError,
        ValueError,
    ):
        return None


def summarize(gate, model, text, opener=None, timeout=120, image=None, ctx=None):
    """The sentence, or None when the gate or model is unavailable. `image` =
    the collage's JPEG bytes, sent alongside the text; `ctx` = day_context."""
    user = prompt_text(text, ctx)
    if image:
        user = [
            {"type": "text", "text": user},
            {
                "type": "image_url",
                "image_url": {
                    "url": "data:image/jpeg;base64," + base64.b64encode(image).decode()
                },
            },
        ]
    content = chat(gate, model, PROMPT, user, opener, timeout)
    if content is None:
        return None
    line = " ".join(content.split()).strip().strip('*_"«» ')
    return line or None


COMMITS_PROMPT = """\
Tu résumes une journée de travail sur un projet perso à partir des titres de ses commits (un par ligne). Écris en français, concis, comme une note de carnet.
Format exact : d'abord UNE phrase d'accroche qui nomme les fonctionnalités ou correctifs marquants (jamais le nom du dépôt, aucune formule creuse), puis une ligne vide, puis 2 à 6 puces « - » regroupant les commits par sujet.
Reste factuel : n'invente rien qui n'est pas dans les titres, ni numéro de version, ni de PR.
"""


def commit_summary(gate, model, subjects, opener=None):
    """(intro, bullets) of a day's commit titles through the gate, or None."""
    content = chat(gate, model, COMMITS_PROMPT, "\n".join(subjects), opener, 180)
    if not content:
        return None
    lines = [l.rstrip() for l in content.splitlines()]
    bullets = [l for l in lines if l.lstrip().startswith("- ")]
    intro = " ".join(l.strip() for l in lines if l.strip() and l not in bullets)
    return (intro, bullets) if intro else None
