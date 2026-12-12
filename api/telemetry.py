"""OpenTelemetry setup for the Journal API."""

from fastapi import FastAPI
from opentelemetry import logs, metrics, trace
from opentelemetry.exporter.otlp.proto.grpc.log_exporter import OTLPLogExporter
from opentelemetry.exporter.otlp.proto.grpc.metric_exporter import OTLPMetricExporter
from opentelemetry.exporter.otlp.proto.grpc.trace_exporter import OTLPSpanExporter
from opentelemetry.instrumentation.fastapi import FastAPIInstrumentor
from opentelemetry.instrumentation.logging import LoggingInstrumentor
from opentelemetry.sdk.logs import LoggerProvider
from opentelemetry.sdk.logs.export import BatchLogRecordProcessor
from opentelemetry.sdk.metrics import MeterProvider
from opentelemetry.sdk.metrics.export import PeriodicExportingMetricReader
from opentelemetry.sdk.resources import SERVICE_NAME, Resource
from opentelemetry.sdk.trace import TracerProvider
from opentelemetry.sdk.trace.export import BatchSpanProcessor

SERVICE_NAME_VALUE = "journal-api"


def configure_telemetry(app: FastAPI) -> None:
    """Set up tracing, metrics and log providers, and instrument the FastAPI app."""
    resource = Resource.create({SERVICE_NAME: SERVICE_NAME_VALUE})
    # Tracing
    trace_provider = TracerProvider(resource=resource)
    otlp_span_exporter = OTLPSpanExporter()
    batch_span_processor = BatchSpanProcessor(otlp_span_exporter)
    trace_provider.add_span_processor(batch_span_processor)
    trace.set_tracer_provider(tracer_provider=trace_provider)
    # Metrics
    otlp_metric_exporter = OTLPMetricExporter()
    exporting_metric_reader = PeriodicExportingMetricReader(
        otlp_metric_exporter,
        export_interval_millis=5000,
    )
    metric_provider = MeterProvider(
        metric_readers=[exporting_metric_reader],
        resource=resource,
    )
    metrics.set_meter_provider(metric_provider)
    # Logs
    logger_provider = LoggerProvider(resource=resource)
    otlp_log_exporter = OTLPLogExporter()
    batch_log_processor = BatchLogRecordProcessor(otlp_log_exporter)
    logger_provider.add_log_record_processor(batch_log_processor)
    logs.set_logger_provider(logger_provider=logger_provider)
    FastAPIInstrumentor.instrument_app(app=app)


def configure_log_correlation() -> None:
    """Connects stdlib logging to OTel."""
    LoggingInstrumentor().instrument(inject_trace_context=True)
