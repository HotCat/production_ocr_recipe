// Exercise the production speed policy against SDK capability/error responses.
#include "FrameSpeed.hpp"
#include <sstream>
#include <stdexcept>
#include <iostream>

static int calls, requested, setStatus, readStatus, readback;
extern "C" {
CameraSdkStatus CameraSetFrameSpeed(CameraHandle, int mode) {
    ++calls;
    requested = mode;
    return setStatus;
}
CameraSdkStatus CameraGetFrameSpeed(CameraHandle, int* mode) {
    *mode = readback;
    return readStatus;
}
}

void check(int count, int expected, int setResult, int readResult,
           int actual, bool success, const char* message) {
    calls = 0;
    requested = -1;
    setStatus = setResult;
    readStatus = readResult;
    readback = actual;
    tSdkCameraCapbility capability = {};
    capability.iFrameSpeedDesc = count;
    std::ostringstream log;
    if (mindvision::setHighestFrameSpeed(1, capability, log) != success ||
        calls != (count > 0 ? 1 : 0) || requested != expected ||
        log.str().find(message) == std::string::npos)
        throw std::runtime_error("frame speed policy failed: " + log.str());
}

int main() {
    check(2, 1, 0, 0, 1, true, "Highest frame-speed mode=1");
    check(3, 2, 0, 0, 2, true, "Highest frame-speed mode=2");
    check(1, 0, 0, 0, 0, true, "Highest frame-speed mode=0");
    check(0, -1, 0, 0, 0, false, "no frame-speed modes");
    check(-1, -1, 0, 0, 0, false, "no frame-speed modes");
    check(2, 1, -1, 0, 1, false, "cannot set highest");
    check(2, 1, 0, -1, 1, false, "verification failed");
    check(2, 1, 0, 0, 0, false, "verification failed");
    std::cout << "PASS: MindVision supported speed ranges, SDK failures and readback verification" << std::endl;
}
