from pathlib import Path

from sqlalchemy import create_engine, event
from sqlalchemy.ext.declarative import declarative_base
from sqlalchemy.orm import sessionmaker
from app.config import get_settings

settings = get_settings()


def create_engine_from_directory(directory: str):
    """Read the access again for each new connection, and renew the connections every hour: a password that
    changes needs no restart."""
    engine = create_engine("postgresql://", pool_pre_ping=True, pool_recycle=3600)

    @event.listens_for(engine, "do_connect")
    def read_access(dialect, connection_record, cargs, cparams):
        def read(name: str) -> str:
            return Path(directory, name).read_text().strip()

        cparams.update(
            host=read("host"), port=read("port"), dbname=read("database"), user=read("username"), password=read("password")
        )
        ca = Path(directory, "ca.crt")
        if ca.exists():
            cparams.update(sslmode="verify-full", sslrootcert=str(ca))

    return engine


if settings.database_dir:
    engine = create_engine_from_directory(settings.database_dir)
else:
    # Either DATABASE_URL, or the individual parameters
    engine = create_engine(settings.get_database_url(), pool_pre_ping=True)
SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)

Base = declarative_base()


def get_db():
    db = SessionLocal()
    try:
        yield db
    finally:
        db.close()
