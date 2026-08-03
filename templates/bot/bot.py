"""
Скелет Telegram-бота __NAME__ (long polling). Заменяй своей логикой.
- токен только из окружения (BOT_TOKEN);
- к БД — по docker-имени postgres через DATABASE_URL;
- состояние — в БД или /app/data (именованный том), не в слое контейнера.
"""
import logging
import os

from telegram import Update
from telegram.ext import Application, CommandHandler, ContextTypes

logging.basicConfig(
    format="%(asctime)s %(levelname)s %(name)s %(message)s", level=logging.INFO
)
log = logging.getLogger("__NAME__")

BOT_TOKEN = os.environ["BOT_TOKEN"]


async def start(update: Update, context: ContextTypes.DEFAULT_TYPE) -> None:
    await update.message.reply_text("__NAME__ на связи.")


def main() -> None:
    app = Application.builder().token(BOT_TOKEN).build()
    app.add_handler(CommandHandler("start", start))
    log.info("__NAME__ запущен (polling)")
    app.run_polling(allowed_updates=Update.ALL_TYPES)


if __name__ == "__main__":
    main()
