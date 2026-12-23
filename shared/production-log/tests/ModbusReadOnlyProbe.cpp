// Read-only diagnostic using the same Modbus implementation as the OCR apps.
#include "modbus.h"
#include <chrono>
#include <ctime>
#include <iomanip>
#include <iostream>
#include <stdexcept>
#include <thread>

static int number(const char* text, int low, int high) {
    std::string input(text);
    size_t end = 0;
    int value = std::stoi(input, &end);
    if (end != input.size() || value < low || value > high)
        throw std::runtime_error("numeric argument outside permitted range: " + input);
    return value;
}

int main(int argc, char** argv) {
    if (argc != 8) {
        std::cerr << "Usage: probe HOST PORT SLAVE REGISTER EXPECTED SAMPLES INTERVAL_MS\n";
        return 2;
    }
    try {
        const int port = number(argv[2], 1, 65535);
        const int slave = number(argv[3], 1, 247);
        const int address = number(argv[4], 0, 65535);
        const int expected = number(argv[5], 0, 65535);
        const int samples = number(argv[6], 1, 100);
        const int interval = number(argv[7], 100, 5000);
        modbus plc(argv[1], port);
        plc.modbus_set_slave_id(slave);
        std::cout << "READ ONLY host=" << argv[1] << " port=" << port
                  << " slave=" << slave << " holding_register=" << address
                  << " expected=" << expected << " samples=" << samples << std::endl;
        if (!plc.modbus_connect()) {
            std::cerr << "FAIL: cannot connect to Modbus endpoint\n";
            return 2;
        }
        int matches = 0, errors = 0;
        for (int i = 0; i < samples; ++i) {
            uint16_t value = 0;
            const int status = plc.modbus_read_holding_registers(address, 1, &value);
            const std::time_t now = std::time(nullptr);
            std::cout << '\n' << std::put_time(std::localtime(&now), "%Y-%m-%dT%H:%M:%S%z")
                      << " sample=" << i + 1 << " register=" << address;
            if (status != 0 || plc.err) {
                ++errors;
                std::cout << " ERROR status=" << status << " reason=" << plc.error_msg;
            } else {
                const bool matched = value == expected;
                matches += matched;
                std::cout << " value=" << value << (matched ? " MATCH" : " NO MATCH");
            }
            std::cout << std::endl;
            if (i + 1 < samples)
                std::this_thread::sleep_for(std::chrono::milliseconds(interval));
        }
        std::cout << "SUMMARY register=" << address << " expected=" << expected
                  << " matches=" << matches << '/' << samples << " errors=" << errors << '\n';
        // No writes, acknowledgements or register reset are performed.
        return errors ? 2 : matches ? 0 : 1;
    } catch (const std::exception& failure) {
        std::cerr << "FAIL: " << failure.what() << '\n';
        return 2;
    }
}
