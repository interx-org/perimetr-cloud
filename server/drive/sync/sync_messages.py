"""Translate only the fixed terminal messages, never customer data or paths."""
import json
from pathlib import Path


LANGUAGES = ('ru', 'en', 'tr', 'zh', 'fr', 'de', 'es', 'pt', 'ar')
CATALOG = json.loads(Path(__file__).with_name('messages.json').read_text(encoding='utf-8'))


def language(value):
    return value.lower().split('.')[0].replace('_', '-').split('-')[0]


def translator(code):
    # The catalog keys are fixed Russian UI messages, never arbitrary input.
    return CATALOG[code].__getitem__
