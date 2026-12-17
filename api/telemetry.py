"""OpenTelemetry setup for the Journal API."""

import logging

from fastapi import FastAPI
from microsoft.opentelemetry import use_microsoft_opentelemetry
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.instrumentation.logging import LoggingInstrumentor
from opentelemetry.sdk.resources import SERVICE_NAME, Resource

from api.config import Settings

SERVICE_NAME_VALUE = "journal-api"

# The Azure SDK logs every HTTP request it makes at INFO, headers included, and
# the Azure Monitor exporter makes one for each telemetry upload. That buries
# the API's own log lines, so keep only its warnings and errors.
AZURE_SDK_LOGGER = "azure"


def quiet_azure_sdk_logging() -> None:
    """Show only warnings and errors from the Azure SDK's loggers."""
    logging.getLogger(AZURE_SDK_LOGGER).setLevel(logging.WARNING)


def configure_telemetry(app: FastAPI) -> None:
    """Instrument the FastAPI application."""
    FastAPIInstrumentor.instrument_app(app=app)


def start_telemetry(settings: Settings) -> None:
    """Set up OTel providers (exporting to Azure Monitor when configured) and log correlation."""
    quiet_azure_sdk_logging()
    connection_string = settings.applicationinsights_connection_string

    use_microsoft_opentelemetry(
        enable_azure_monitor=connection_string is not None,
        azure_monitor_connection_string=connection_string.get_secret_value()
        if connection_string
        else None,
        resource=Resource.create({SERVICE_NAME: SERVICE_NAME_VALUE}),
        instrumentation_options={"fastapi": {"enabled": False}},
        logger_name="api",
    )

    LoggingInstrumentor().instrument(
        inject_trace_context=True,
        enable_log_auto_instrumentation=False,
    )
