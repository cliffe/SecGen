#!/usr/bin/ruby
require_relative '../../../../../../lib/objects/local_hackerbot_config_generator.rb'

class SIEMLab < HackerbotConfigGenerator

  attr_accessor :desktop_ip
  attr_accessor :siem_ip
  attr_accessor :sudo_program

  def initialize
    super
    self.module_name = 'Hackerbot Config Generator SIEM'
    self.title = 'SIEM'

    self.local_dir = File.expand_path('../../',__FILE__)
    self.templates_path = "#{self.local_dir}/templates/"
    self.config_template_path = "#{self.local_dir}/templates/lab.xml.erb"

    self.desktop_ip = []
    self.siem_ip = []
    self.sudo_program = []
  end

  def get_options_array
    super + [['--desktop_ip', GetoptLong::REQUIRED_ARGUMENT],
             ['--siem_ip', GetoptLong::REQUIRED_ARGUMENT],
             ['--sudo_program', GetoptLong::REQUIRED_ARGUMENT]]
  end

  def process_options(opt, arg)
    super
    case opt
      when '--desktop_ip'
        self.desktop_ip << arg
      when '--siem_ip'
        self.siem_ip << arg
      when '--sudo_program'
        self.sudo_program << arg
    end
  end

end

SIEMLab.new.run
