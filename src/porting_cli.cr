require "./porting"
require "./porting/app"

exit Porting::App.run(ARGV, program_name: "porting")
