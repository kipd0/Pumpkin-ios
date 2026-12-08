#include <stdbool.h>
#include <stdint.h>

enum {
    PumpkinStopped = 0,
    PumpkinStarting,
    PumpkinRunning,
    PumpkinStopping,
    PumpkinFailed
};

bool pumpkin_ios_prepare(void);
int32_t pumpkin_ios_run(const char *documents);
int32_t pumpkin_ios_status(void);
bool pumpkin_ios_stop(void);
bool pumpkin_ios_command(const char *command);
void pumpkin_ios_log(const char *message);

typedef struct { uint64_t ticks; uint64_t nanos; } PumpkinMonitorSample;
PumpkinMonitorSample pumpkin_ios_metrics(void);
