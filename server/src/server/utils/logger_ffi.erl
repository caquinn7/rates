-module(logger_ffi).
-export([log_lazy/2]).

%% Tag lazy OTP reports with glight's report_cb so glight renders successful
%% reports as structured logs while OTP still catches builder crashes natively.
log_lazy(Level, BuildReport) ->
    logger:log(Level, BuildReport, nil, #{report_cb => fun glight_ffi:format_report/1}),
    nil.
