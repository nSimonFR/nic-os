"""
One-sentence summary on top of a journal-daily memo, through tiny-llm-gate.

The model sees the memo's visible text and the day's photo collage: links,
collapsed <details> blocks (meeting titles, family history), the past-facing
sections, birthdays, project and work notes are stripped first, since the default
model runs in the cloud.
"""

import base64
import hashlib
import json
import re
import socket
import urllib.error
import urllib.request

PROMPT = """\
Tu écris la phrase d'accroche d'une entrée de journal personnel (celui de Nicolas, à Paris). Elle dit ce qui définit CETTE journée : ce qu'il voudra retrouver en la relisant dans un an.

Priorités, de la plus forte à la plus faible :
1. Ce qui sort de l'ordinaire : voyage, vol, nouveau lieu, sortie ou événement à l'agenda (théâtre, concert, fête, dîner), visite chez des proches.
2. Les moments marquants : un record 🏆, séance d'escalade (surtout un niveau franchi ⬆️ ou des flashs), longue sortie.
3. Le reste, seulement si la journée n'a rien d'autre.

Ignore la routine, sauf si elle est vraiment hors norme : la météo (seulement si extrême : neige, canicule, tempête), la musique écoutée, les séries d'affilée 🔥, le nombre de pas, les trajets domicile-travail, les réunions de travail, l'électricité, les dépenses, les prélèvements et la paperasse.
Les anniversaires et la généalogie ne comptent que s'ils sont un événement de l'agenda.
Pour dire où s'est passée la journée, fie-toi aux lieux des photos et des trajets, pas au lieu ni au titre d'un événement de l'agenda : un rendez-vous peut être annulé ou déplacé.
Une mosaïque des photos du jour peut accompagner l'entrée : sers-t'en pour comprendre la journée (lieu, activité, repas, compagnie), sans décrire les photos ni deviner qui y figure.
Les lignes « Airbnb · Nom » sont des voyageurs qui louent son appartement : ne les mentionne jamais.
🏡 marque un lieu de vie : Alfie, c'est chez lui (y être n'est pas un événement) ; les autres 🏡 sont chez des proches.
L'entrée tutoie Nicolas ; toi, écris avec sa voix, à la première personne. Ne nomme un lien de parenté que s'il est écrit dans l'entrée.

Si rien ne ressort, quelques mots suffisent (« Journée de travail tranquille. », « Dimanche calme à la maison. ») ; n'écris jamais « rien de marquant » ni « sans événement ».
S'il y a plusieurs moments, garde l'ordre de la journée (les heures sont dans l'entrée).

Forme : une seule phrase en français, 20 mots au plus, de préférence nominale, comme une note de carnet (« Matinée à Lisbonne, puis dîner chez des amis. »). Énonce les faits sans inventer de ressenti ni d'action (pas de « j'ai appris », « j'ai fêté », « j'ai profité »). Pas de remplissage : ni météo, ni trajet, ni formule creuse (« sans autre événement », « journée bien remplie ») pour allonger. Aucun chiffre sauf s'il fait la journée, pas d'emoji, pas de guillemets.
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


def source_hash(text, image_key=""):
    """Changes with the visible text, the photos or the prompt: any one means a new sentence."""
    return hashlib.sha256((PROMPT + visible(text) + image_key).encode()).hexdigest()[
        :16
    ]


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


def summarize(gate, model, text, opener=None, timeout=120, image=None):
    """The sentence, or None when the gate or model is unavailable. `image` =
    the collage's JPEG bytes, sent alongside the text."""
    user = visible(text)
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
