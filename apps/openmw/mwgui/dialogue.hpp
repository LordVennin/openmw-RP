#ifndef MWGUI_DIALOGE_H
#define MWGUI_DIALOGE_H

#include <memory>
#include <optional>

#include "referenceinterface.hpp"
#include "windowbase.hpp"

#include "bookpage.hpp"

#include "../mwbase/dialoguemanager.hpp"
#include "../mwdialogue/keywordsearch.hpp"

#include <MyGUI_Delegate.h>

namespace Gui
{
    class AutoSizedTextBox;
    class MWList;
}

namespace MWGui
{
    class DialogueWindow;

    class ResponseCallback : public MWBase::DialogueManager::ResponseCallback
    {
        DialogueWindow* mWindow;
        bool mNeedMargin;

    public:
        ResponseCallback(DialogueWindow* win, bool needMargin = true)
            : mWindow(win)
            , mNeedMargin(needMargin)
        {
        }

        void addResponse(std::string_view title, std::string_view text) override;

        void updateTopics() const;
    };

    class PersuasionDialog : public WindowModal
    {
    public:
        PersuasionDialog(std::unique_ptr<ResponseCallback> callback);

        void onOpen() override;

        MyGUI::Widget* getDefaultKeyFocus() override;

    protected:
        bool onControllerButtonEvent(const SDL_ControllerButtonEvent& arg) override;

    private:
        std::unique_ptr<ResponseCallback> mCallback;

        int mInitialGoldLabelWidth;
        int mInitialMainWidgetWidth;

        MyGUI::Button* mCancelButton;
        MyGUI::Button* mAdmireButton;
        MyGUI::Button* mIntimidateButton;
        MyGUI::Button* mTauntButton;
        MyGUI::Button* mBribe10Button;
        MyGUI::Button* mBribe100Button;
        MyGUI::Button* mBribe1000Button;
        MyGUI::Widget* mActionsBox;
        Gui::AutoSizedTextBox* mGoldLabel;

        std::vector<MyGUI::Button*> mButtons;
        size_t mControllerFocus = 0;

        void adjustAction(MyGUI::Widget* action, int& totalHeight);

        void onCancel(MyGUI::Widget* sender);
        void onPersuade(MyGUI::Widget* sender);
    };

    struct Link
    {
        virtual ~Link() = default;
        virtual void activated() = 0;
    };

    struct Topic : Link
    {
        MyGUI::delegates::MultiDelegate<const std::string&> eventTopicActivated;
        Topic(const std::string& id)
            : mTopicId(id)
        {
        }
        std::string mTopicId;
        void activated() override;
    };

    struct Choice : Link
    {
        MyGUI::delegates::MultiDelegate<int> eventChoiceActivated;
        Choice(int id)
            : mChoiceId(id)
        {
        }
        int mChoiceId;
        void activated() override;
    };

    // A choice added by a Lua script (openmw.llm); clicking it sends a "choice:<id>" dialogue action
    struct LuaChoice : Link
    {
        MyGUI::delegates::MultiDelegate<const std::string&> eventLuaChoiceActivated;
        LuaChoice(const std::string& id)
            : mChoiceId(id)
        {
        }
        std::string mChoiceId;
        void activated() override;
    };

    struct Goodbye : Link
    {
        MyGUI::delegates::MultiDelegate<> eventActivated;
        void activated() override;
    };

    struct DialogueText
    {
        virtual ~DialogueText() = default;
        virtual void write(std::shared_ptr<BookTypesetter> typesetter, const MWDialogue::KeywordSearch& keywordSearch,
            std::unordered_map<std::string, std::unique_ptr<Link>>& topicLinks) const = 0;
        std::string mText;
    };

    struct Response : DialogueText
    {
        Response(std::string_view text, std::string_view title = {}, bool needMargin = true);
        void write(std::shared_ptr<BookTypesetter> typesetter, const MWDialogue::KeywordSearch& keywordSearch,
            std::unordered_map<std::string, std::unique_ptr<Link>>& topicLinks) const override;
        std::string mTitle;
        bool mNeedMargin;
    };

    struct Message : DialogueText
    {
        Message(std::string_view text);
        void write(std::shared_ptr<BookTypesetter> typesetter, const MWDialogue::KeywordSearch& keywordSearch,
            std::unordered_map<std::string, std::unique_ptr<Link>>& topicLinks) const override;
    };

    class DialogueWindow : public WindowBase, public ReferenceInterface
    {
    public:
        DialogueWindow();

        void onTradeComplete();

        bool exit() override;

        void notifyLinkClicked(TypesetBook::InteractiveId link);

        void setPtr(const MWWorld::Ptr& actor) override;

        /// @return true if stale keywords were updated successfully
        bool setKeywords(const std::list<std::string>& keyWord);

        void addResponse(std::string_view title, std::string_view text, bool needMargin = true);

        void addMessageBox(std::string_view text);

        /// Free text input under the history, used by Lua scripts (openmw.llm). Hidden by default.
        /// While disabled, the input shows `hint` instead of the typed text.
        /// A non-empty `recallLabel` shows a button next to the input that sends the "recall" dialogue action.
        void setTextInput(bool visible, bool enabled, std::string_view hint, std::string_view recallLabel);

        /// Clickable choices from Lua scripts, drawn like vanilla dialogue choices: pairs of (id, label).
        /// An empty list removes them.
        void setLuaChoices(std::vector<std::pair<std::string, std::string>> choices);

        /// While a Lua script is busy (an NPC's reply is being written), Goodbye and Escape can't close the window.
        void setLuaBusy(bool busy);

        /// A response that grows while a Lua script streams it in: the first call adds it, later calls replace its
        /// text, until endLiveResponse().
        void setLiveResponse(std::string_view text);
        void endLiveResponse();

        /// After topics were learned outside a vanilla response: refreshes the topic list and the history's topic links
        void refreshTopics();

        /// Asks the actor about a topic, as clicking it in the topic list does (vanilla response, choices, result script)
        void activateTopic(const std::string& topicId) { onTopicActivated(topicId); }

        void onFrame(float dt) override;
        void clear() override { resetReference(); }

        void updateTopics();

        void onClose() override;

        std::string_view getWindowIdForLua() const override { return "Dialogue"; }

    protected:
        void updateTopicsPane();
        bool isCompanion(const MWWorld::Ptr& actor);
        bool isCompanion();

        void onSelectListItem(const std::string& topic, int id);
        void onByeClicked(MyGUI::Widget* sender);
        void onMouseWheel(MyGUI::Widget* sender, int rel);
        void onWindowResize(MyGUI::Window* sender);
        void onTopicActivated(const std::string& topicId);
        void onChoiceActivated(int id);
        void onGoodbyeActivated();

        void onScrollbarMoved(MyGUI::ScrollBar* sender, size_t pos);

        void onTextInputAccept(MyGUI::EditBox* sender);
        void onRecallClicked(MyGUI::Widget* sender);
        void onLuaChoiceActivated(const std::string& id);

        void updateHistory(bool scrollbar = false);

        void onReferenceUnavailable() override;

        bool onControllerButtonEvent(const SDL_ControllerButtonEvent& arg) override;

    private:
        void updateDisposition();
        void restock();
        void deleteLater();
        void redrawTopicsList();

        bool mIsCompanion;
        std::list<std::string> mKeywords;

        std::vector<std::unique_ptr<DialogueText>> mHistoryContents;
        std::vector<std::pair<std::string, int>> mChoices;
        std::vector<std::pair<std::string, std::string>> mLuaChoices;
        std::vector<BookTypesetter::Style*> mChoiceStyles;
        bool mGoodbye;
        bool mLuaBusy = false;
        // Index in mHistoryContents of the response set by setLiveResponse, if one is growing
        std::optional<std::size_t> mLiveResponse;

        std::vector<std::unique_ptr<Link>> mLinks;
        std::unordered_map<std::string, std::unique_ptr<Link>> mTopicLinks;

        std::vector<std::unique_ptr<Link>> mDeleteLater;

        MWDialogue::KeywordSearch mKeywordSearch;

        BookPage* mHistory;
        Gui::MWList* mTopicsList;
        MyGUI::ScrollBar* mScrollBar;
        MyGUI::ProgressBar* mDispositionBar;
        MyGUI::TextBox* mDispositionText;
        MyGUI::Button* mGoodbyeButton;
        MyGUI::Widget* mHistoryBox;
        MyGUI::Widget* mHistoryContainer;
        MyGUI::EditBox* mTextInput;
        MyGUI::Button* mRecallButton;

        PersuasionDialog mPersuasionDialog;

        MyGUI::IntSize mCurrentWindowSize;

        std::unique_ptr<ResponseCallback> mCallback;
        std::unique_ptr<ResponseCallback> mGreetingCallback;

        void setControllerFocus(size_t index, bool focused);
        size_t mControllerFocus = 0;
        int mControllerChoice = -1;

        void updateTopicFormat();
    };
}
#endif
