#ifndef MWLUA_LLMHTTP_H
#define MWLUA_LLMHTTP_H

#include <memory>
#include <optional>
#include <string>

#include <httplib.h>
#ifdef __APPLE__
// macOS headers pulled in by httplib define nil, which breaks sol::nil
#undef nil
#endif

#include <components/llm/server.hpp>

namespace MWLua
{
    // Why requests can't go to `address` with this build, or nullopt if they can
    inline std::optional<std::string> unsupportedAddress(const LLM::ServerAddress& address)
    {
#ifndef CPPHTTPLIB_SSL_ENABLED
        if (address.mScheme == "https")
            return "https:// addresses need a build with OpenSSL; use http://";
#endif
        return std::nullopt;
    }

    // An HTTP client for the AI server at `address`, sending its API key with every request. The address must be
    // supported (unsupportedAddress): httplib throws on https without SSL.
    inline std::unique_ptr<httplib::Client> makeLlmClient(const LLM::ServerAddress& address)
    {
        auto client = std::make_unique<httplib::Client>(address.origin());
        if (!address.mApiKey.empty())
            client->set_default_headers({ { "Authorization", "Bearer " + address.mApiKey } });
        return client;
    }

    // A request path on the server at `address`, e.g. "/completion" behind its base path
    inline std::string llmPath(const LLM::ServerAddress& address, const char* path)
    {
        return address.mBasePath + path;
    }
}

#endif // MWLUA_LLMHTTP_H
